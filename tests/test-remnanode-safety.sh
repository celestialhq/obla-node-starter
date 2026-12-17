#!/usr/bin/env bash
# Safety nets in remnanode.sh: IP lookup that can
# neither hang nor kill the script, verified Xray replacement with rollback,
# set -e-safe counters, pull retry status, running-only status and the
# per-command CLI options. Docker, curl and the network are stubbed.
# shellcheck disable=SC2034  # globals are read by the eval'd production code
. "$(cd "$(dirname "$0")" && pwd)/lib/harness.sh"
SUITE_NAME="remnanode-safety"
NODE_SCRIPT="${1:-$REPO_ROOT/remnanode.sh}"

load_function_from() {
    local code
    code=$(awk -v name="$2" '
        $0 == name "() {" { inside = 1 }
        inside { print }
        inside && $0 == "}" { exit }
    ' "$1")
    [ -n "$code" ] || { echo "Missing function: $2 in $1" >&2; exit 1; }
    eval "$code"
}
load_node_function() { load_function_from "$NODE_SCRIPT" "$1"; }

SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/bin" "$SANDBOX/tmp"
export TMPDIR="$SANDBOX/tmp"

# The scripts target GNU sed (sed -i without a suffix). On BSD hosts use gsed.
if ! sed --version >/dev/null 2>&1; then
    if command -v gsed >/dev/null 2>&1; then
        ln -s "$(command -v gsed)" "$SANDBOX/bin/sed"
    else
        GNU_SED_MISSING=true
    fi
fi
PATH="$SANDBOX/bin:$PATH"

load_node_function colorized_echo

echo "== $SUITE_NAME =="

# ---------------------------------------------------------------------------
# N1: public IP lookup
# ---------------------------------------------------------------------------
load_node_function resolve_node_ip

CURL_LOG="$SANDBOX/curl.log"
curl() {
    echo "$*" >> "$CURL_LOG"
    case " $* " in
        *" -4 "*) [ -n "$STUB_IP4" ] && { printf '%s\n' "$STUB_IP4"; return 0; }; return 7 ;;
        *" -6 "*) [ -n "$STUB_IP6" ] && { printf '%s\n' "$STUB_IP6"; return 0; }; return 7 ;;
    esac
    return 7
}

: > "$CURL_LOG"; NODE_IP=""; STUB_IP4=""; STUB_IP6=""
out=$( set -e; resolve_node_ip; echo "alive:$NODE_IP" ); rc=$?
it "a failed IP lookup does not kill the caller under set -e"
assert_success "$rc"
it "a failed IP lookup yields 'unknown'"
assert_eq "$out" 'alive:unknown'
it "every lookup is bounded by --max-time"
assert_eq "$(grep -c -- '--max-time' "$CURL_LOG")" "$(wc -l < "$CURL_LOG" | tr -d ' ')"

NODE_IP=""; STUB_IP4=""; STUB_IP6="2001:db8::1"
resolve_node_ip
it "IPv6 is tried when IPv4 fails"
assert_eq "$NODE_IP" '2001:db8::1'

NODE_IP=""; STUB_IP4="<html>blocked</html>"; STUB_IP6=""
resolve_node_ip
it "a non-address reply (captive portal, error page) is not shown as the IP"
assert_eq "$NODE_IP" 'unknown'

: > "$CURL_LOG"; NODE_IP="192.0.2.7"; STUB_IP4="198.51.100.1"
resolve_node_ip
it "an already resolved IP is reused without another lookup"
assert_eq "$NODE_IP:$(wc -l < "$CURL_LOG" | tr -d ' ')" '192.0.2.7:0'
unset -f curl

# The whole script: commands that do not show the IP never touch the network.
cat > "$SANDBOX/bin/curl" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$SANDBOX/script-curl.log"
exit 7
STUB
chmod +x "$SANDBOX/bin/curl"
: > "$SANDBOX/script-curl.log"
out=$(bash "$NODE_SCRIPT" version 2>&1); rc=$?
it "'version' succeeds with the IP lookup service unreachable"
assert_success "$rc"
it "'version' does not look up the public IP"
assert_eq "$(wc -l < "$SANDBOX/script-curl.log" | tr -d ' ')" 0

# ---------------------------------------------------------------------------
# N9: per-command help and options
# ---------------------------------------------------------------------------
out=$(bash "$NODE_SCRIPT" up --help 2>&1); rc=$?
it "'up --help' exits 0 instead of calling an undefined function"
assert_success "$rc"
it "'up --help' shows the up options"
assert_contains "$out" '--no-logs'
out=$(bash "$NODE_SCRIPT" logs -h 2>&1); rc=$?
it "'logs -h' shows the logs options"
assert_contains "$out" '--no-follow'
out=$(bash "$NODE_SCRIPT" status -n 2>&1); rc=$?
it "-n is rejected for commands that do not take it"
assert_rc "$rc" 1
it "the rejection names the commands that accept -n"
assert_contains "$out" "'up', 'restart' or 'logs'"
it "up/restart/logs receive their options from the dispatcher"
dispatch=$(grep -E '^    (up|restart|logs)\) ' "$NODE_SCRIPT")
assert_eq "$(printf '%s\n' "$dispatch" | grep -c 'COMMAND_ARGS\[@\]')" 3
rm -f "$SANDBOX/bin/curl"

# ---------------------------------------------------------------------------
# N2 / N5: verified Xray download, test-run, swap and rollback
# ---------------------------------------------------------------------------
for fn in file_sha256 restore_xray_backup stage_and_swap_xray install_xray_release; do
    load_node_function "$fn"
done

ARCH=64
DATA_DIR="$SANDBOX/data"
XRAY_FILE="$DATA_DIR/xray"
GEOIP_FILE="$DATA_DIR/geoip.dat"
GEOSITE_FILE="$DATA_DIR/geosite.dat"
RELEASES="$SANDBOX/releases"
mkdir -p "$DATA_DIR" "$RELEASES"

# curl serves release assets from $RELEASES/<tag>/<file>.
curl() {
    local out="" url="" prev=""
    for arg in "$@"; do
        [ "$prev" = "-o" ] && out="$arg"
        case "$arg" in https://*) url="$arg" ;; esac
        prev="$arg"
    done
    local tag file
    tag=$(printf '%s' "$url" | awk -F/ '{print $(NF-1)}')
    file=${url##*/}
    [ -f "$RELEASES/$tag/$file" ] || return 22
    cp "$RELEASES/$tag/$file" "$out"
}

# make_release <tag> <xray script body> [dgst: good|bad|none]
make_release() {
    local tag="$1" body="$2" dgst="${3:-good}" build="$SANDBOX/build-$1"
    mkdir -p "$build" "$RELEASES/$tag"
    printf '#!/usr/bin/env bash\n%s\n' "$body" > "$build/xray"
    chmod +x "$build/xray"
    echo "geoip-$tag" > "$build/geoip.dat"
    echo "geosite-$tag" > "$build/geosite.dat"
    rm -f "$RELEASES/$tag/Xray-linux-64.zip"
    (cd "$build" && zip -q "$RELEASES/$tag/Xray-linux-64.zip" xray geoip.dat geosite.dat)
    local sum
    sum=$(file_sha256 "$RELEASES/$tag/Xray-linux-64.zip")
    case "$dgst" in
        good) printf 'MD5= 0\nSHA1= 0\nSHA2-256= %s\nSHA2-512= 0\n' "$sum" > "$RELEASES/$tag/Xray-linux-64.zip.dgst" ;;
        bad)  printf 'SHA2-256= %064d\n' 0 > "$RELEASES/$tag/Xray-linux-64.zip.dgst" ;;
        none) rm -f "$RELEASES/$tag/Xray-linux-64.zip.dgst" ;;
        junk) printf '<html>not a digest</html>\n' > "$RELEASES/$tag/Xray-linux-64.zip.dgst" ;;
    esac
}

install_old() {
    printf '#!/usr/bin/env bash\necho "Xray 1.0.0 (old)"\n' > "$XRAY_FILE"
    chmod +x "$XRAY_FILE"
    echo geoip-old > "$GEOIP_FILE"
    echo geosite-old > "$GEOSITE_FILE"
    rm -f "$XRAY_FILE.bak"
}

make_release v26.1.1 'echo "Xray 26.1.1 (Xray, Penetrates Everything.)"'
make_release v26.6.6 'echo "segfault" >&2; exit 139'
make_release v26.7.7 'echo "Xray 26.7.7"' bad
make_release v26.8.8 'echo "Xray 26.8.8"' none
# Runs from the temp dir, fails once it is in $DATA_DIR: exercises rollback
# after the swap.
make_release v26.9.9 'case "$0" in */data/*) exit 1 ;; esac; echo "Xray 26.9.9"'

make_release v26.10.10 'echo "Xray 26.10.10"' junk

install_old
out=$(install_xray_release v26.10.10 2>&1); rc=$?
it "a .dgst without a SHA2-256 line fails closed"
assert_rc "$rc" 1
it "and the current binary is untouched"
assert_contains "$("$XRAY_FILE" version)" '1.0.0'

install_old
install_xray_release v26.1.1 >/dev/null 2>&1
out=$(install_xray_release v26.1.1 2>&1)
it "reinstalling the same version keeps the older build in xray.bak"
assert_contains "$("$XRAY_FILE.bak")" '1.0.0'
it "and says so"
assert_contains "$out" 'keeping the existing'

install_old
trap 'echo caller-trap' INT
install_xray_release v26.1.1 >/dev/null 2>&1
it "the caller's INT trap is restored after the install"
assert_contains "$(trap -p INT)" 'caller-trap'
trap - INT

install_old
# A stale archive from an older run must never be what gets installed.
make_release stale 'echo "Xray 0.0.1 (stale)"'
cp "$RELEASES/stale/Xray-linux-64.zip" "$DATA_DIR/Xray-linux-64.zip"
out=$(install_xray_release v26.1.1 2>&1); rc=$?
it "a verified release installs"
assert_success "$rc"
it "the new binary is in place"
assert_contains "$("$XRAY_FILE" version)" '26.1.1'
it "the previous binary is kept as xray.bak"
assert_contains "$("$XRAY_FILE.bak")" '1.0.0'
it "geo files come from the new release"
assert_eq "$(cat "$GEOIP_FILE")" 'geoip-v26.1.1'
it "the checksum was verified"
assert_contains "$out" 'checksum verified'
it "a stale zip in the data dir is ignored"
assert_not_contains "$("$XRAY_FILE" version)" 'stale'
it "the temp dir is cleaned up"
assert_eq "$(find "$TMPDIR" -mindepth 1 | wc -l | tr -d ' ')" 0
rm -f "$DATA_DIR/Xray-linux-64.zip"

install_old
out=$(install_xray_release v26.6.6 2>&1); rc=$?
it "a binary that does not run is rejected"
assert_rc "$rc" 1
it "a rejected binary leaves the current one untouched"
assert_contains "$("$XRAY_FILE")" '1.0.0'
it "a rejected binary leaves the geo files untouched"
assert_eq "$(cat "$GEOIP_FILE")" 'geoip-old'
it "a rejected binary leaves no staging file behind"
assert_file_missing "$XRAY_FILE.new"

install_old
out=$(install_xray_release v26.7.7 2>&1); rc=$?
it "a checksum mismatch is rejected"
assert_rc "$rc" 1
it "a checksum mismatch is reported"
assert_contains "$out" 'SHA-256 mismatch'
it "a checksum mismatch leaves the current binary untouched"
assert_contains "$("$XRAY_FILE")" '1.0.0'

install_old
out=$(install_xray_release v26.8.8 2>&1); rc=$?
it "a release without .dgst still installs"
assert_success "$rc"
it "a release without .dgst warns that integrity was not verified"
assert_contains "$out" 'integrity not verified'

install_old
out=$(install_xray_release v26.9.9 2>&1); rc=$?
it "a binary that fails after the swap is reported"
assert_rc "$rc" 1
it "a binary that fails after the swap is rolled back"
assert_contains "$("$XRAY_FILE")" '1.0.0'

install_old
out=$(install_xray_release v404 2>&1); rc=$?
it "a failed download is reported"
assert_rc "$rc" 1
it "a failed download leaves the current binary untouched"
assert_contains "$("$XRAY_FILE")" '1.0.0'
it "a failed download leaves no temp files"
assert_eq "$(find "$TMPDIR" -mindepth 1 | wc -l | tr -d ' ')" 0

it "no installer path downloads with wget or extracts over the live data dir"
assert_eq "$(grep -cE 'wget |unzip -o "\$\{xray_filename\}"' "$NODE_SCRIPT")" 0

unset -f curl

# ---------------------------------------------------------------------------
# N4: restore_to_container_default under set -e
# ---------------------------------------------------------------------------
if [ "${GNU_SED_MISSING:-}" = true ]; then
    echo "  (skipping restore_to_container_default: GNU sed not available)"
else
    for fn in restore_to_container_default create_backup restore_backup cleanup_old_backups \
              get_service_property_indentation get_indentation_from_compose escape_for_sed \
              find_node_service_range node_compose_edit_volumes; do
        load_node_function "$fn"
    done
    check_running_as_root() { :; }
    validate_compose_file() { return 0; }
    restart_command() { echo "restarted $*" >> "$SANDBOX/restart.log"; }

    COMPOSE_FILE="$SANDBOX/docker-compose.yml"
    LOG_DIR="/var/log/remnanode"
    cat > "$COMPOSE_FILE" <<EOF
services:
  remnanode:
    container_name: remnanode
    image: remnawave/node:latest
    restart: always
    volumes:
      - $XRAY_FILE:/usr/local/bin/xray
      - $GEOIP_FILE:/usr/local/share/xray/geoip.dat
      - $LOG_DIR:$LOG_DIR
EOF
    out=$( set -e; restore_to_container_default <<< 'n' 2>&1; echo "finished" ); rc=$?
    it "restore_to_container_default survives counting the first remaining volume under set -e"
    assert_success "$rc"
    it "restore_to_container_default runs to completion"
    assert_contains "$out" 'finished'
    it "the external Xray mount is removed"
    assert_not_contains "$(cat "$COMPOSE_FILE")" "$XRAY_FILE"
    it "other volumes are kept and the section stays active"
    assert_contains "$(cat "$COMPOSE_FILE")" "    volumes:"

    # Multi-service compose: only the remnawave/node service is edited.
    cat > "$COMPOSE_FILE" <<EOF
services:
  caddy:
    image: caddy:2
    restart: always
    volumes:
      - /srv/geoip.dat:/data/geoip.dat
  remnanode:
    container_name: remnanode
    image: remnawave/node:latest
    restart: always
    volumes:
      - $XRAY_FILE:/usr/local/bin/xray
      - $GEOIP_FILE:/usr/local/share/xray/geoip.dat
EOF
    out=$( set -e; restore_to_container_default <<< 'n' 2>&1; echo "finished" )
    it "multi-service compose: the other service's geoip mount is kept"
    assert_contains "$(cat "$COMPOSE_FILE")" "/srv/geoip.dat:/data/geoip.dat"
    it "multi-service compose: the other service's volumes key stays active"
    assert_eq "$(grep -c '^    volumes:' "$COMPOSE_FILE")" "1"
    it "multi-service compose: the node's now-empty volumes key is commented out"
    assert_contains "$(cat "$COMPOSE_FILE")" "    # volumes:"
    it "multi-service compose: the node's Xray mount is gone"
    assert_not_contains "$(cat "$COMPOSE_FILE")" "$XRAY_FILE"

    # Adding mounts goes to the node service only (core-update / setup-logs path)
    add=$(mktemp); drop=$(mktemp)
    echo "$XRAY_FILE:/usr/local/bin/xray" > "$add"
    printf '%s\n' "$XRAY_FILE" ":/usr/local/bin/xray" geoip.dat geosite.dat > "$drop"
    node_compose_edit_volumes "$COMPOSE_FILE" "$add" "$drop"
    node_compose_edit_volumes "$COMPOSE_FILE" "$add" "$drop"
    it "adding twice leaves exactly one Xray mount"
    assert_eq "$(grep -c ':/usr/local/bin/xray' "$COMPOSE_FILE")" "1"
    it "the Xray mount lands under the node service"
    assert_eq "$(awk '/^  remnanode:/{n=1} n && /usr\/local\/bin\/xray/{print "yes"; exit}' "$COMPOSE_FILE")" "yes"
    it "the other service still has its own mount"
    assert_contains "$(cat "$COMPOSE_FILE")" "/srv/geoip.dat:/data/geoip.dat"
    cat > "$SANDBOX/env.yml" <<EOF
services:  # main stack
  remnanode:  # the node
    image: "remnawave/node:latest"
    environment:
      - XRAY_PATH=$XRAY_FILE
      - GEO=/opt/geoip.dat
    volumes:
      # external core
      - $XRAY_FILE:/usr/local/bin/xray

      - $GEOIP_FILE:/usr/local/share/xray/geoip.dat
    restart: always
EOF
    node_compose_edit_volumes "$SANDBOX/env.yml" "" "$drop"
    it "dropping mounts never touches environment: items"
    assert_contains "$(cat "$SANDBOX/env.yml")" "XRAY_PATH=$XRAY_FILE"
    it "environment: items containing geoip.dat survive too"
    assert_contains "$(cat "$SANDBOX/env.yml")" "GEO=/opt/geoip.dat"
    it "comments on services:/service lines are tolerated and mounts are dropped"
    assert_not_contains "$(cat "$SANDBOX/env.yml")" ":/usr/local/bin/xray"
    it "properties after the volumes list are kept"
    assert_contains "$(cat "$SANDBOX/env.yml")" "    restart: always"
    cat > "$SANDBOX/env2.yml" <<EOF
services:
  remnanode:
    image: remnawave/node:latest
    volumes:
      - $XRAY_FILE:/usr/local/bin/xray
    environment:
      - XRAY_PATH=$XRAY_FILE
      - GEO=/opt/geoip.dat
EOF
    node_compose_edit_volumes "$SANDBOX/env2.yml" "" "$drop"
    it "environment: after volumes: keeps items that match the drop patterns"
    assert_contains "$(cat "$SANDBOX/env2.yml")" "XRAY_PATH=$XRAY_FILE"
    it "and the matching volume item itself is dropped"
    assert_not_contains "$(cat "$SANDBOX/env2.yml")" ":/usr/local/bin/xray"
    printf 'services:\n  web:\n    image: nginx\n' > "$SANDBOX/nonode.yml"
    it "no remnawave/node service: the helper refuses"
    if node_compose_edit_volumes "$SANDBOX/nonode.yml" "$add" ""; then fail "edited a file without a node service"; else pass; fi
    rm -f "$add" "$drop"
fi

# ---------------------------------------------------------------------------
# N12: docker_pull_with_retry status
# ---------------------------------------------------------------------------
load_node_function docker_pull_with_retry
sleep() { :; }
enable_ipv4_preference() { :; }
PULL_CALLS="$SANDBOX/pull.calls"
: > "$PULL_CALLS"
fake_compose() {
    echo x >> "$PULL_CALLS"
    if [ "$(wc -l < "$PULL_CALLS")" -ge 3 ]; then
        echo 'dial tcp [2001:db8::1]:443: connect: network is unreachable'
    else
        echo 'Error response from daemon: timeout'
    fi
    return 1
}
COMPOSE=fake_compose
APP_NAME=remnanode
out=$(docker_pull_with_retry 2>&1); rc=$?
it "a pull that fails on every attempt returns failure even when the last error is IPv6"
assert_rc "$rc" 1

: > "$PULL_CALLS"
fake_compose() { echo "pulled"; return 0; }
out=$(docker_pull_with_retry 2>&1); rc=$?
it "a successful pull still returns success"
assert_success "$rc"

# ---------------------------------------------------------------------------
# N8: running-only status
# ---------------------------------------------------------------------------
load_node_function is_remnanode_up
load_node_function remnanode_has_containers
is_remnanode_installed() { return 0; }
detect_compose() { :; }
fake_compose() { echo "abc123"; }
docker() {
    [ "$1" = inspect ] && { echo "$STUB_RUNNING"; return 0; }
    return 1
}
STUB_RUNNING=false
it "an exited container is not reported as up"
is_remnanode_up; assert_rc "$?" 1
it "an exited container still counts for down/logs/uninstall"
remnanode_has_containers; assert_success "$?"
STUB_RUNNING=true
it "a running container is reported as up"
is_remnanode_up; assert_success "$?"
fake_compose() { :; }
it "no containers is not up"
is_remnanode_up; assert_rc "$?" 1
unset -f docker

# ---------------------------------------------------------------------------
# N6: secrets file permissions
# ---------------------------------------------------------------------------
load_node_function prepare_secret_file
load_node_function secure_env_files
ENV_FILE="$SANDBOX/app/.env"
mkdir -p "$SANDBOX/app"
perm() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
( umask 022; prepare_secret_file "$ENV_FILE"; echo "SECRET_KEY=x" > "$ENV_FILE" )
it "a new .env is owner-only even under umask 022"
assert_eq "$(perm "$ENV_FILE")" 600
( umask 022; echo "SECRET_KEY=x" > "$ENV_FILE.backup.1"; chmod 644 "$ENV_FILE" )
secure_env_files
it "an existing .env is tightened to 600"
assert_eq "$(perm "$ENV_FILE")" 600
it "existing .env backups are tightened to 600"
assert_eq "$(perm "$ENV_FILE.backup.1")" 600

# ---------------------------------------------------------------------------
# N10
# ---------------------------------------------------------------------------
it "the update summary uses the real script version"
assert_eq "$(grep -c 'current_script_version' "$NODE_SCRIPT")" 0

# ---------------------------------------------------------------------------
# xray-log-out / xray-log-err: s6-overlay (node >= 2.8.0) vs supervisord
# ---------------------------------------------------------------------------
for f in detect_xray_log_layout xray_logs_preflight xray_log_out xray_log_err; do
    load_node_function "$f"
done
eval "$(grep -E '^XRAY_(S6_LOG|SUPERVISOR_OUT_LOG|SUPERVISOR_ERR_LOG|ERROR_PATTERN)=' "$NODE_SCRIPT")"
is_remnanode_installed() { return 0; }
is_remnanode_up() { return 0; }
detect_compose() { :; }
APP_NAME=remnanode
CROOT="$SANDBOX/container"     # stands in for the container filesystem
DLOG="$SANDBOX/docker-exec.log"
docker() {
    [ "$1" = exec ] || return 1
    shift
    while [ "${1#-}" != "$1" ]; do shift; done   # -it / -t
    shift                                        # container name
    echo "$*" >> "$DLOG"
    case "$1" in
        test) [ "$2" = -f ] && [ -f "$CROOT$3" ] && return 0
              [ "$2" = -d ] && [ -d "$CROOT$3" ] && return 0; return 1 ;;
        cat)  cat "$CROOT$2" ;;
        stat) wc -c < "$CROOT${*: -1}" | tr -d ' ' ;;
        tail) # "follow" = print what is there, then stop
              local f="${*: -1}"; [ "$2" = "-n" ] && [ "$3" = 0 ] && { printf 'NEW [Error] after follow\r\n'; return 0; }
              cat "$CROOT$f" ;;
    esac
}

rm -rf "$CROOT"; mkdir -p "$CROOT/var/log/xray"; : > "$DLOG"
cat > "$CROOT/var/log/xray/current" <<'LOG'
2026/12/10 10:00:00.000001 [Info] core: Xray 26.10.10 started
2026/12/10 10:00:01.000001 [Warning] core: something odd
2026/12/10 10:00:02.000001 from 1.2.3.4:5 accepted tcp:example.com:443 [vless-in >> direct]
2026/12/10 10:00:03.000001 [Error] app/proxyman/inbound: connection ends > EOF
panic: runtime error: invalid memory address
LOG
it "s6 node: layout points at /var/log/xray/current"
assert_eq "$(detect_xray_log_layout)" "s6 /var/log/xray/current"
out=$(xray_log_out 2>&1)
it "s6 node: xray-log-out follows the combined log"
assert_contains "$(cat "$DLOG")" "tail -n 100 -f /var/log/xray/current"
it "s6 node: xray-log-out never reads the old supervisor path"
assert_not_contains "$(cat "$DLOG")" "supervisor"
out=$(xray_log_err 2>&1)
it "s6 node: xray-log-err shows warnings"
assert_contains "$out" "[Warning] core: something odd"
it "s6 node: xray-log-err shows errors"
assert_contains "$out" "[Error] app/proxyman/inbound"
it "s6 node: xray-log-err shows Go panics"
assert_contains "$out" "panic: runtime error"
it "s6 node: xray-log-err hides info and access lines"
assert_not_contains "$out" "accepted tcp"
it "s6 node: xray-log-err keeps following new error lines (CR from the pty stripped)"
assert_contains "$out" "NEW [Error] after follow"
assert_not_contains "$out" $'\r'

printf '2026/12/10 [Info] all good\n' > "$CROOT/var/log/xray/current"
it "s6 node: no warnings/errors -> says so"
assert_contains "$(xray_log_err 2>&1)" "No warnings or errors"

rm -rf "$CROOT"; mkdir -p "$CROOT/var/log/xray"
it "s6 node before Xray's first line: friendly message, no failure"
assert_contains "$(xray_log_out 2>&1; echo "rc=$?")" "rc=0"

rm -rf "$CROOT"; mkdir -p "$CROOT/var/log/supervisor"; : > "$DLOG"
printf 'out line\n' > "$CROOT/var/log/supervisor/xray.out.log"
printf 'err line\n' > "$CROOT/var/log/supervisor/xray.err.log"
it "supervisord node (< 2.8.0): out log still used"
xray_log_out >/dev/null 2>&1
assert_contains "$(cat "$DLOG")" "tail -n 100 -f /var/log/supervisor/xray.out.log"
it "supervisord node: err log still used"
assert_contains "$(xray_log_err 2>&1)" "err line"

# ---------------------------------------------------------------------------
# roscomvpn mounts
# ---------------------------------------------------------------------------
load_node_function find_node_service_range
load_node_function node_compose_edit_volumes
load_node_function roscomvpn_compose_mounts
load_node_function create_backup
load_node_function restore_backup
load_node_function enable_cert_volume_command
validate_compose_file() { return 0; }
check_running_as_root() { return 0; }
detect_compose() { COMPOSE="docker compose"; }
ROSCOMVPN_GEOIP_FILE="/opt/remnawave/xray/share/geoip-roscomvpn.dat"
ROSCOMVPN_GEOSITE_FILE="/opt/remnawave/xray/share/geosite-roscomvpn.dat"

RC_COMPOSE="$SANDBOX/rc-compose.yml"
write_node_compose() {
    cat > "$RC_COMPOSE" <<'YML'
services:
  remnanode:
    container_name: remnanode
    image: remnawave/node:latest
    network_mode: host
    env_file:
      - .env
    # volumes:
    #   - /dev/shm:/dev/shm
YML
}

write_node_compose
it "roscomvpn mounts: commented volumes key becomes active with both mounts"
roscomvpn_compose_mounts "$RC_COMPOSE"; rc=$?
assert_success "$rc"
assert_contains "$(cat "$RC_COMPOSE")" "- /opt/remnawave/xray/share/geoip-roscomvpn.dat:/usr/local/bin/geoip-roscomvpn.dat:ro"
assert_contains "$(cat "$RC_COMPOSE")" "- /opt/remnawave/xray/share/geosite-roscomvpn.dat:/usr/local/bin/geosite-roscomvpn.dat:ro"
assert_eq "$(grep -c '^    volumes:' "$RC_COMPOSE")" "1"

it "roscomvpn mounts: running twice leaves exactly two roscomvpn lines"
roscomvpn_compose_mounts "$RC_COMPOSE"
assert_eq "$(grep -c 'roscomvpn.dat' "$RC_COMPOSE")" "2"

cat > "$RC_COMPOSE" <<'YML'
services:
  panel:
    image: remnawave/backend:latest
    volumes:
      - ./data:/data
  remnanode:
    image: remnawave/node:latest
    network_mode: host
YML
roscomvpn_compose_mounts "$RC_COMPOSE"
it "roscomvpn mounts: only the node service gets the mounts"
assert_eq "$(sed -n '/^  remnanode:/,$p' "$RC_COMPOSE" | grep -c 'roscomvpn.dat')" "2"
assert_eq "$(sed -n '1,/^  remnanode:/p' "$RC_COMPOSE" | grep -c 'roscomvpn.dat')" "0"

it "roscomvpn mounts: no node service -> failure"
printf 'services:\n  web:\n    image: nginx\n' > "$RC_COMPOSE"
roscomvpn_compose_mounts "$RC_COMPOSE" >/dev/null 2>&1; rc=$?
assert_rc 1 "$rc"

# update_core / restore_to_container_default drop lists must keep our mounts
write_node_compose
roscomvpn_compose_mounts "$RC_COMPOSE"
XRAY_FILE="/var/lib/remnanode/xray"
dropf="$SANDBOX/drop.txt"; addf="$SANDBOX/add.txt"
# Take the drop list from the production code (update_core_command and
# restore_to_container_default must carry the identical line).
drop_line=$(grep -F 'printf '"'"'%s\n'"'"' "$XRAY_FILE" ":/usr/local/bin/xray"' "$NODE_SCRIPT" | sed 's/^[[:space:]]*//' | sort -u)
it "core-update and restore-to-default share one production drop-list line"
assert_eq "$(grep -cF 'printf '"'"'%s\n'"'"' "$XRAY_FILE" ":/usr/local/bin/xray"' "$NODE_SCRIPT")" "2"
assert_eq "$(printf '%s\n' "$drop_line" | wc -l | tr -d ' ')" "1"
eval "${drop_line%% > *}" > "$dropf"
echo "$XRAY_FILE:/usr/local/bin/xray" > "$addf"
node_compose_edit_volumes "$RC_COMPOSE" "$addf" "$dropf"
it "roscomvpn mounts survive the core-update drop list"
assert_eq "$(grep -c 'roscomvpn.dat' "$RC_COMPOSE")" "2"
node_compose_edit_volumes "$RC_COMPOSE" "" "$dropf"
it "roscomvpn mounts survive the restore-to-default drop list"
assert_eq "$(grep -c 'roscomvpn.dat' "$RC_COMPOSE")" "2"

it "roscomvpn: remnanode.sh uses neither wget nor python3"
assert_eq "$(grep -c 'wget \|python3' "$NODE_SCRIPT")" "0"

it "roscomvpn: '<cmd> --help' exits 0"
printf "#!/bin/sh\nexit 0\n" > "$SANDBOX/bin/clear"; chmod +x "$SANDBOX/bin/clear"
out=$(bash "$NODE_SCRIPT" roscomvpn --help 2>&1); rc=$?
assert_success "$rc"
assert_contains "$out" "roscomvpn"
assert_contains "$out" "Install/refresh roscomvpn geodata"
# C3: the real dispatcher reaches the right handlers (unique first output line)
it "dispatcher: 'roscomvpn' runs roscomvpn_command"
out=$(bash "$NODE_SCRIPT" roscomvpn 2>&1); rc=$?
assert_contains "$out" "RemnaNode not installed"
it "dispatcher: 'enable-cert-volume' runs enable_cert_volume_command"
out=$(bash "$NODE_SCRIPT" enable-cert-volume 2>&1); rc=$?
assert_contains "$out" "Enable Shared Certificate Volume"
it "dispatcher case lines map to the right handlers"
assert_eq "$(grep -c '^    roscomvpn) roscomvpn_command ;;$' "$NODE_SCRIPT")" "1"
assert_eq "$(grep -c '^    enable-cert-volume) enable_cert_volume_command ;;$' "$NODE_SCRIPT")" "1"
it "unknown commands do not print the usage screen"
out=$(bash "$NODE_SCRIPT" no-such-cmd 2>&1); rc=$?
assert_rc 1 "$rc"
assert_contains "$out" "Unknown command"

it "roscomvpn: --roscomvpn outside install is rejected"
out=$(bash "$NODE_SCRIPT" up --roscomvpn 2>&1); rc=$?
assert_rc 1 "$rc"
assert_contains "$out" "only allowed with 'install'"

# B1: updater overwrites in place (same inode) and never truncates on failure
load_blocks roscomvpn-updater
load_node_function setup_roscomvpn_cron
load_node_function install_roscomvpn_geodata
APP_NAME="remnanode"; APP_DIR="$SANDBOX/ros-app"; mkdir -p "$APP_DIR"
ROSCOMVPN_SHARE_DIR="$SANDBOX/ros-share"; mkdir -p "$ROSCOMVPN_SHARE_DIR"
ROSCOMVPN_UPDATE_SCRIPT="$APP_DIR/update-roscomvpn-geodata.sh"
write_roscomvpn_update_script
cat > "$SANDBOX/bin/curl" <<'STUB'
#!/bin/sh
out=""; while [ $# -gt 0 ]; do [ "$1" = "-o" ] && out="$2"; shift; done
[ -n "$CURL_STUB_FAIL" ] && exit 22
head -c 3000 /dev/zero | tr '\0' "$CURL_STUB_CHAR" > "$out"
STUB
chmod +x "$SANDBOX/bin/curl"
printf 'old' > "$ROSCOMVPN_SHARE_DIR/geoip-roscomvpn.dat"
printf 'old' > "$ROSCOMVPN_SHARE_DIR/geosite-roscomvpn.dat"
ino_before=$(stat -c %i "$ROSCOMVPN_SHARE_DIR/geoip-roscomvpn.dat")
CURL_STUB_CHAR=N CURL_STUB_FAIL="" bash "$ROSCOMVPN_UPDATE_SCRIPT" >/dev/null 2>&1; rc=$?
it "roscomvpn updater: success rewrites the file in place (same inode, new content)"
assert_success "$rc"
assert_eq "$(stat -c %i "$ROSCOMVPN_SHARE_DIR/geoip-roscomvpn.dat")" "$ino_before"
assert_eq "$(head -c 1 "$ROSCOMVPN_SHARE_DIR/geoip-roscomvpn.dat")" "N"
assert_eq "$(wc -c < "$ROSCOMVPN_SHARE_DIR/geoip-roscomvpn.dat" | tr -d ' ')" "3000"
it "roscomvpn updater: no temp files left behind"
assert_eq "$(ls -A "$ROSCOMVPN_SHARE_DIR" | grep -c '^\.geo\.')" "0"
CURL_STUB_CHAR=X CURL_STUB_FAIL=1 bash "$ROSCOMVPN_UPDATE_SCRIPT" >/dev/null 2>&1; rc=$?
it "roscomvpn updater: failed download exits non-zero and keeps the old content"
assert_rc 1 "$rc"
assert_eq "$(head -c 1 "$ROSCOMVPN_SHARE_DIR/geosite-roscomvpn.dat")" "N"
it "roscomvpn updater: says the new data is applied on the next restart"
assert_contains "$(cat "$ROSCOMVPN_UPDATE_SCRIPT")" "next Xray/node restart"
# C2: a failing in-place write restores the previous content
mkdir -p "$SANDBOX/catshim"
cat > "$SANDBOX/catshim/cat" <<'STUB'
#!/bin/sh
# Fails (after a short write) when copying a staging file; passes everything else.
case "$1" in
    */.geo.bak.*) exec /bin/cat "$@" ;;
    */.geo.*) head -c 100 "$1"; exit 1 ;;
esac
exec /bin/cat "$@"
STUB
chmod +x "$SANDBOX/catshim/cat"
cat > "$SANDBOX/bin/curl" <<'STUB'
#!/bin/sh
out=""; while [ $# -gt 0 ]; do [ "$1" = "-o" ] && out="$2"; shift; done
head -c 5000 /dev/zero | tr '\0' 'Q' > "$out"
STUB
ino_before=$(stat -c %i "$ROSCOMVPN_SHARE_DIR/geoip-roscomvpn.dat")
cp "$ROSCOMVPN_SHARE_DIR/geoip-roscomvpn.dat" "$SANDBOX/geoip.orig"
PATH="$SANDBOX/catshim:$PATH" bash "$ROSCOMVPN_UPDATE_SCRIPT" >/dev/null 2>&1; rc=$?
it "roscomvpn updater: failing write -> rc 1, original content restored in place"
assert_rc 1 "$rc"
assert_files_identical "$ROSCOMVPN_SHARE_DIR/geoip-roscomvpn.dat" "$SANDBOX/geoip.orig"
assert_eq "$(stat -c %i "$ROSCOMVPN_SHARE_DIR/geoip-roscomvpn.dat")" "$ino_before"
it "roscomvpn updater: failing write leaves no staging or backup files"
assert_eq "$(ls -A "$ROSCOMVPN_SHARE_DIR" | grep -c '^\.geo\.')" "0"

it "roscomvpn updater: undersized download is rejected"
cat > "$SANDBOX/bin/curl" <<'STUB'
#!/bin/sh
out=""; while [ $# -gt 0 ]; do [ "$1" = "-o" ] && out="$2"; shift; done
printf 'tiny' > "$out"
STUB
bash "$ROSCOMVPN_UPDATE_SCRIPT" >/dev/null 2>&1; rc=$?
assert_rc 1 "$rc"
assert_eq "$(wc -c < "$ROSCOMVPN_SHARE_DIR/geoip-roscomvpn.dat" | tr -d ' ')" "3000"

# B2: decoy mounts with a longer target survive
cat > "$RC_COMPOSE" <<'YML'
services:
  remnanode:
    image: remnawave/node:latest
    volumes:
      - /x/geoip.bak:/usr/local/bin/geoip-roscomvpn.dat.backup:ro
      - /x/geosite.bak:/usr/local/bin/geosite-roscomvpn.dat.backup:ro
YML
roscomvpn_compose_mounts "$RC_COMPOSE"; roscomvpn_compose_mounts "$RC_COMPOSE"
it "roscomvpn mounts: decoy mounts with longer targets are kept"
assert_contains "$(cat "$RC_COMPOSE")" ":/usr/local/bin/geoip-roscomvpn.dat.backup:ro"
assert_contains "$(cat "$RC_COMPOSE")" ":/usr/local/bin/geosite-roscomvpn.dat.backup:ro"
assert_eq "$(grep -c 'roscomvpn.dat:ro' "$RC_COMPOSE")" "2"

# C1: mounts without a mode suffix / quoted are replaced; decoys stay
cat > "$RC_COMPOSE" <<'YML'
services:
  remnanode:
    image: remnawave/node:latest
    volumes:
      - /old/geoip:/usr/local/bin/geoip-roscomvpn.dat
      - "/old/geosite:/usr/local/bin/geosite-roscomvpn.dat"  # quoted
      - '/x/other:/usr/local/bin/geoip-roscomvpn.dat.backup:ro'
YML
roscomvpn_compose_mounts "$RC_COMPOSE"
it "roscomvpn mounts: no-suffix and quoted forms are replaced, exactly one item per target"
assert_eq "$(grep -c 'geoip-roscomvpn.dat\(:ro\)\?[\"\x27]\?\s*$' "$RC_COMPOSE")" "1"
assert_eq "$(grep -c '/usr/local/bin/geosite-roscomvpn.dat' "$RC_COMPOSE")" "1"
assert_not_contains "$(cat "$RC_COMPOSE")" "/old/"
assert_contains "$(cat "$RC_COMPOSE")" "/usr/local/bin/geoip-roscomvpn.dat.backup:ro"

# B3: cron failures are reported
ROSCOMVPN_CRON_FILE="$SANDBOX/no-such-dir/cron-roscomvpn"
out=$(setup_roscomvpn_cron 2>&1); rc=$?
it "roscomvpn cron: unwritable cron file -> non-zero"
assert_rc 1 "$rc"
assert_not_contains "$out" "cron created"
write_node_compose
COMPOSE_FILE="$RC_COMPOSE"
ROSCOMVPN_GEOIP_FILE="$ROSCOMVPN_SHARE_DIR/geoip-roscomvpn.dat"
ROSCOMVPN_GEOSITE_FILE="$ROSCOMVPN_SHARE_DIR/geosite-roscomvpn.dat"
cat > "$SANDBOX/bin/curl" <<'STUB'
#!/bin/sh
out=""; while [ $# -gt 0 ]; do [ "$1" = "-o" ] && out="$2"; shift; done
head -c 3000 /dev/zero | tr '\0' 'Z' > "$out"
STUB
out=$(install_roscomvpn_geodata 2>&1); rc=$?
it "roscomvpn install: cron failure is reported and returns non-zero"
assert_rc 1 "$rc"
assert_contains "$out" "NOT scheduled"
ROSCOMVPN_CRON_FILE="$SANDBOX/cron-roscomvpn"
out=$(install_roscomvpn_geodata 2>&1); rc=$?
it "roscomvpn install: happy path succeeds with a cron file"
assert_success "$rc"
assert_file_exists "$ROSCOMVPN_CRON_FILE"

# ---------------------------------------------------------------------------
# cert volume
# ---------------------------------------------------------------------------
DOCKER_LOG="$SANDBOX/docker.log"; : > "$DOCKER_LOG"; DOCKER_UP_FAIL=""; DOCKER_EXEC_FAIL=""
docker() {
    echo "$*" >> "$DOCKER_LOG"
    case " $* " in
        *" up "*) [ -n "$DOCKER_UP_FAIL" ] && return 1 ;;
        *" exec "*) [ -n "$DOCKER_EXEC_FAIL" ] && return 1 ;;
    esac
    return 0
}
sleep() { :; }
APP_NAME="remnanode"; APP_DIR="$SANDBOX/cv-app"; mkdir -p "$APP_DIR"
COMPOSE_FILE="$SANDBOX/cv-compose.yml"
SHARED_SSL_BASE="$SANDBOX/shared-ssl"
CERT_MOUNT_TARGET="/etc/ssl/selfsteal"
mkdir -p "$SHARED_SSL_BASE/a.example" "$SHARED_SSL_BASE/b.example"
for d in a.example b.example; do
    : > "$SHARED_SSL_BASE/$d/fullchain.crt"; : > "$SHARED_SSL_BASE/$d/private.key"
done
cat > "$COMPOSE_FILE" <<'YML'
services:
  remnanode:
    image: remnawave/node:latest
    network_mode: host
YML
cp "$COMPOSE_FILE" "$SANDBOX/cv-orig.yml"

CERT_DIR=""
out=$(enable_cert_volume_command 2>&1); rc=$?
it "cert volume: two certificate dirs without --cert-dir -> failure"
assert_rc 1 "$rc"
assert_contains "$out" "Multiple"
assert_files_identical "$COMPOSE_FILE" "$SANDBOX/cv-orig.yml"

rm -rf "$SHARED_SSL_BASE/b.example"; CERT_DIR=""
out=$(enable_cert_volume_command 2>&1); rc=$?
it "cert volume: single dir is auto-detected and mounted once"
assert_success "$rc"
assert_eq "$(grep -c ':/etc/ssl/selfsteal:ro' "$COMPOSE_FILE")" "1"
assert_contains "$(cat "$COMPOSE_FILE")" "- $SHARED_SSL_BASE/a.example:/etc/ssl/selfsteal:ro"

mkdir -p "$SANDBOX/other-ssl"; : > "$SANDBOX/other-ssl/fullchain.crt"; : > "$SANDBOX/other-ssl/private.key"
CERT_DIR="$SANDBOX/other-ssl"
enable_cert_volume_command >/dev/null 2>&1
it "cert volume: rerun with another dir keeps exactly one mount"
assert_eq "$(grep -c ':/etc/ssl/selfsteal' "$COMPOSE_FILE")" "1"
assert_contains "$(cat "$COMPOSE_FILE")" "- $SANDBOX/other-ssl:/etc/ssl/selfsteal:ro"

rm -f "$SANDBOX/other-ssl/private.key"; cp "$COMPOSE_FILE" "$SANDBOX/cv-before.yml"
out=$(enable_cert_volume_command 2>&1); rc=$?
it "cert volume: missing private.key -> failure, compose unchanged"
assert_rc 1 "$rc"
assert_files_identical "$COMPOSE_FILE" "$SANDBOX/cv-before.yml"

it "cert volume: --cert-dir outside enable-cert-volume is rejected"
out=$(bash "$NODE_SCRIPT" install --cert-dir /x 2>&1); rc=$?
assert_rc 1 "$rc"

# B4: relative --cert-dir becomes absolute; half-populated dirs are not candidates
mkdir -p "$SANDBOX/rel/ssl"; : > "$SANDBOX/rel/ssl/fullchain.crt"; : > "$SANDBOX/rel/ssl/private.key"
CERT_DIR="ssl"
out=$( cd "$SANDBOX/rel" && enable_cert_volume_command 2>&1 ); rc=$?
it "cert volume: relative --cert-dir is written to compose as an absolute path"
assert_success "$rc"
assert_contains "$(cat "$COMPOSE_FILE")" "- $SANDBOX/rel/ssl:/etc/ssl/selfsteal:ro"
CERT_DIR="$SANDBOX/does-not-exist"
out=$(enable_cert_volume_command 2>&1); rc=$?
it "cert volume: nonexistent --cert-dir -> failure"
assert_rc 1 "$rc"
rm -rf "$SHARED_SSL_BASE"; mkdir -p "$SHARED_SSL_BASE/half" "$SHARED_SSL_BASE/full"
: > "$SHARED_SSL_BASE/half/fullchain.crt"
: > "$SHARED_SSL_BASE/full/fullchain.crt"; : > "$SHARED_SSL_BASE/full/private.key"
CERT_DIR=""
out=$(enable_cert_volume_command 2>&1); rc=$?
it "cert volume: a dir with only fullchain.crt is not an auto-detect candidate"
assert_success "$rc"
assert_contains "$(cat "$COMPOSE_FILE")" "- $SHARED_SSL_BASE/full:/etc/ssl/selfsteal:ro"

# B2: decoy target survives
cat > "$COMPOSE_FILE" <<'YML'
services:
  remnanode:
    image: remnawave/node:latest
    volumes:
      - /x:/etc/ssl/selfsteal-preview:ro
YML
CERT_DIR="$SHARED_SSL_BASE/full"
enable_cert_volume_command >/dev/null 2>&1
it "cert volume: a mount with a longer target (selfsteal-preview) is kept"
assert_contains "$(cat "$COMPOSE_FILE")" "- /x:/etc/ssl/selfsteal-preview:ro"
assert_eq "$(grep -c ':/etc/ssl/selfsteal:ro' "$COMPOSE_FILE")" "1"

# C1: no-suffix / quoted mounts of the target are replaced by the new :ro one
for old in '- /srv/current-ssl:/etc/ssl/selfsteal' '- "/srv/current-ssl:/etc/ssl/selfsteal"' "- '/srv/current-ssl:/etc/ssl/selfsteal:rw'"; do
    cat > "$COMPOSE_FILE" <<YML
services:
  remnanode:
    image: remnawave/node:latest
    volumes:
      $old
      - /x:/etc/ssl/selfsteal-preview:ro
YML
    CERT_DIR="$SHARED_SSL_BASE/full"
    enable_cert_volume_command >/dev/null 2>&1
    it "cert volume: replaces existing mount [$old]"
    assert_eq "$(grep -c '/etc/ssl/selfsteal\([:"\x27 ]\|$\)' "$COMPOSE_FILE")" "1"
    assert_contains "$(cat "$COMPOSE_FILE")" "- $SHARED_SSL_BASE/full:/etc/ssl/selfsteal:ro"
    assert_not_contains "$(cat "$COMPOSE_FILE")" "/srv/current-ssl"
    assert_contains "$(cat "$COMPOSE_FILE")" "- /x:/etc/ssl/selfsteal-preview:ro"
done

# B5: failing recreate / failing verification restores the compose backup
for mode in UP EXEC; do
    cp "$SANDBOX/cv-orig.yml" "$COMPOSE_FILE"; : > "$DOCKER_LOG"
    DOCKER_UP_FAIL=""; DOCKER_EXEC_FAIL=""
    [ "$mode" = UP ] && DOCKER_UP_FAIL=1 || DOCKER_EXEC_FAIL=1
    CERT_DIR="$SHARED_SSL_BASE/full"
    out=$(enable_cert_volume_command 2>&1); rc=$?
    it "cert volume: $mode failure -> rc 1, compose restored"
    assert_rc 1 "$rc"
    assert_files_identical "$COMPOSE_FILE" "$SANDBOX/cv-orig.yml"
    it "cert volume: $mode failure -> node restarted with the restored file"
    assert_eq "$(grep -c ' up ' "$DOCKER_LOG")" "2"
done
DOCKER_UP_FAIL=""; DOCKER_EXEC_FAIL=""
it "cert volume: uses the project name like the other compose calls"
assert_contains "$(cat "$DOCKER_LOG")" "-p remnanode up -d --force-recreate"
unset -f docker sleep

finish_suite
