#!/usr/bin/env bash
# Certificates in selfsteal.sh: acme.sh issues and renews over HTTP-01 through a webroot
# served by Caddy/Nginx on port 80. No port redirect, no standalone/ALPN, no wrapper script.
#  - webroot helpers, bootstrap certificate, acme.sh conf rewriting
#  - issue flow (argv, force, preflight) and the post-start failure handling
#  - Caddyfile / nginx renders (ACME route before the redirect / stub)
#  - cron handling, reload commands, forced renewal and renew-ssl
#  - external-cert plumbing shared with remnanode
# shellcheck disable=SC2034
SCRIPT_UNDER_TEST="$(cd "$(dirname "$0")/.." && pwd)/selfsteal.sh"
. "$(cd "$(dirname "$0")" && pwd)/lib/harness.sh"
SCRIPT_UNDER_TEST="$REPO_ROOT/selfsteal.sh"
SUITE_NAME="selfsteal-acme"
REMNANODE_SCRIPT="$REPO_ROOT/remnanode.sh"

# Plain function (first column-0 "}" ends it) from the script under test
function_src() { awk -v n="$1" '$0 == n "() {" { f = 1 } f { print } f && $0 == "}" { exit }' "$SCRIPT_UNDER_TEST"; }

# Globals the code under test reads, straight from the script
eval "$(awk '/^(ACME_BOOTSTRAP_ORG|ACME_PREFLIGHT_TRIES|ACME_PREFLIGHT_DELAY|TROJAN_FALLBACK|TROJAN_FALLBACK_PORT|EXTERNAL_CERT|REMNANODE_CONTAINER|SHARED_SSL_BASE|REMNANODE_CERT_MOUNT_TARGET|ACME_SERVER|API_STUB_BODY)=/ { print }' "$SCRIPT_UNDER_TEST")"
CONTENT_MODE=template
CONTENT_MODE_EXPLICIT=false TROJAN_FALLBACK_EXPLICIT=false EXTERNAL_CERT_EXPLICIT=false
ACME_SERVER_EXPLICIT=false REMNANODE_CONTAINER_EXPLICIT=false
load_blocks install-settings acme-webroot acme-issue acme-renew acme-install-flow ssl-dir caddy-api-stub trojan-fallback

log_info() { :; }
log_success() { :; }
log_warning() { :; }
log_error() { :; }
WHITE="" GRAY="" CYAN="" YELLOW="" RED="" GREEN="" BLUE="" NC=""

setup_sandbox
trap teardown_sandbox EXIT
APP_DIR="$SANDBOX/app"; HTML_DIR="$SANDBOX/html"
mkdir -p "$APP_DIR" "$HTML_DIR"
ACME_HOME="$SANDBOX/acme"; mkdir -p "$ACME_HOME"
ACME_LOG="$SANDBOX/acme.log"; CRON_FILE="$SANDBOX/crontab"
export SANDBOX APP_DIR HTML_DIR ACME_HOME ACME_LOG CRON_FILE
ACME_PREFLIGHT_TRIES=2 ACME_PREFLIGHT_DELAY=0
CONTAINER_NAME=web-test REMNANODE_CONTAINER=remnanode
SHARED_SSL_BASE="$SANDBOX/shared-ssl"
WEB_SERVER=nginx MANUAL_SSL_CERT="" MANUAL_SSL_KEY="" FORCE_MODE=true
create_dir_safe() { mkdir -p "$1"; }
stdin_is_terminal() { return 1; }
check_acme_installed() { [ -x "$ACME_HOME/acme.sh" ]; }
install_acme() { return 0; }
ensure_valid_acme_account() { return 0; }
check_firewall_port() { return 0; }

# A "real" (non-bootstrap) certificate for the install flow to hand out
REAL_DIR="$SANDBOX/real"; mkdir -p "$REAL_DIR"
openssl req -x509 -nodes -days 30 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
    -keyout "$REAL_DIR/private.key" -out "$REAL_DIR/fullchain.crt" \
    -subj "/O=Real CA Test/CN=ex.test" -addext "subjectAltName=DNS:ex.test" >/dev/null 2>&1
export REAL_DIR

# --- shims ---------------------------------------------------------------------
cat > "$ACME_HOME/acme.sh" <<'SHIM'
#!/usr/bin/env bash
echo "$*" >> "$ACME_LOG"
case "$1" in
    --issue)
        d=""; prev=""
        for a in "$@"; do [ "$prev" = "-d" ] && d="$a"; prev="$a"; done
        rc="${ACME_ISSUE_RC:-0}"
        if [ "$rc" = 0 ] && [ ! -f "$ACME_HOME/${d}_ecc/$d.conf" ]; then
            mkdir -p "$ACME_HOME/${d}_ecc"
            printf "Le_Domain='%s'\nLe_Alt='no'\nLe_Webroot='%s'\nLe_API='https://acme-v02.api.letsencrypt.org/directory'\nLe_RealFullChainPath='%s/ssl/fullchain.crt'\n" \
                "$d" "$HTML_DIR" "$APP_DIR" > "$ACME_HOME/${d}_ecc/$d.conf"
        fi
        exit "$rc" ;;
    --install-cert)
        kf="" ff=""; prev=""
        for a in "$@"; do
            [ "$prev" = "--key-file" ] && kf="$a"
            [ "$prev" = "--fullchain-file" ] && ff="$a"
            prev="$a"
        done
        [ -n "$kf" ] && cp "$REAL_DIR/private.key" "$kf"
        [ -n "$ff" ] && cp "$REAL_DIR/fullchain.crt" "$ff"
        exit "${ACME_INSTALL_RC:-0}" ;;
    --install-cronjob)
        echo "0 0 * * * \"$ACME_HOME\"/acme.sh --cron --home \"$ACME_HOME\" > /dev/null" >> "$CRON_FILE"
        exit 0 ;;
esac
exit 0
SHIM
chmod +x "$ACME_HOME/acme.sh"

cat > "$SANDBOX/bin/curl" <<'SHIM'
#!/usr/bin/env bash
# Serves files of the webroot for the HTTP-01 preflight (CURL_MODE=fail: unreachable)
[ "${CURL_MODE:-ok}" = ok ] || exit 22
for a in "$@"; do case "$a" in http://127.0.0.1/*) url="$a" ;; esac; done
f="$HTML_DIR${url#http://127.0.0.1}"
[ -f "$f" ] || exit 22
cat "$f"
SHIM
cat > "$SANDBOX/bin/crontab" <<'SHIM'
#!/usr/bin/env bash
# File-backed crontab
if [ "$1" = "-l" ]; then
    [ -f "$CRON_FILE" ] || { echo "no crontab for root" >&2; exit 1; }
    cat "$CRON_FILE"; exit 0
fi
cp "$1" "$CRON_FILE"
SHIM
cat > "$SANDBOX/bin/docker" <<'SHIM'
#!/usr/bin/env bash
echo "$*" >> "$DOCKER_LOG"
case "$1" in
    inspect) exit "${STUB_INSPECT_RC:-0}" ;;
    restart) [ "$2" = "${STUB_RESTART_FAIL_FOR:-}" ] && exit 1; exit 0 ;;
    exec) exit "${STUB_EXEC_RC:-0}" ;;
esac
exit 0
SHIM
chmod +x "$SANDBOX/bin/curl" "$SANDBOX/bin/crontab" "$SANDBOX/bin/docker"
export STUB_INSPECT_RC STUB_RESTART_FAIL_FOR STUB_EXEC_RC CURL_MODE ACME_ISSUE_RC ACME_INSTALL_RC

reset_acme() {
    rm -rf "${ACME_HOME:?}"/*_ecc "${ACME_HOME:?}"/*/ 2>/dev/null
    : > "$ACME_LOG"; : > "$DOCKER_LOG"
    rm -f "$CRON_FILE"
    ACME_ISSUE_RC=0 ACME_INSTALL_RC=0 CURL_MODE=ok
    STUB_INSPECT_RC=0 STUB_RESTART_FAIL_FOR="" STUB_EXEC_RC=0
    ACME_SERVER=letsencrypt EXTERNAL_CERT=false WEB_SERVER=nginx FORCE_MODE=true
    rm -rf "${HTML_DIR:?}"/.well-known "${SANDBOX:?}"/cert
}
hash_of() { sha256sum "$1" | cut -c1-64; }

echo "== $SUITE_NAME =="

# --- T1: the TLS-ALPN / redirect machinery is gone ------------------------------
code_only=$(grep -v '^[[:space:]]*#' "$SCRIPT_UNDER_TEST")

it "no REDIRECT, --alpn, --tlsport, --standalone or fallback-port logic is left"
assert_eq "$(printf '%s\n' "$code_only" | grep -cE -e '--alpn|--tlsport|--standalone|ACME_FALLBACK_PORTS|REDIRECT|dport 443|setup_acme_port_redirect|flush_acme_redirect_port|acme_port_is_reserved|render_acme_renew_wrapper' || true)" "0"

it "no iptables call outside the firewall check"
assert_eq "$(printf '%s\n' "$code_only" | grep -n 'iptables ' | grep -vc 'iptables -w 5 -L INPUT\|iptables -I INPUT\|command -v iptables\|Check iptables\|iptables may be' || true)" "0"

it "cleanup_on_error only reports the exit code (no redirect flushing)"
assert_not_contains "$(function_src cleanup_on_error)" "iptables"

it "--acme-port is a deprecated no-op"
out=$(bash "$SCRIPT_UNDER_TEST" --acme-port 8443 help 2>&1); rc=$?
assert_not_contains "$out" "Unknown option"
assert_contains "$out" "ignored"
assert_contains "$out" "Deprecated"

# --- webroot helpers -----------------------------------------------------------
it "ensure_acme_webroot creates the challenge directory with 755"
reset_acme
ensure_acme_webroot
assert_eq "$(stat -c %a "$HTML_DIR/.well-known/acme-challenge")/$(stat -c %a "$HTML_DIR/.well-known")" "755/755"

it "acme_server_url knows the Let's Encrypt CAs and nothing else"
assert_eq "$(acme_server_url letsencrypt)|$(acme_server_url letsencrypt_test)|$(acme_server_url zerossl)" "https://acme-v02.api.letsencrypt.org/directory|https://acme-staging-v02.api.letsencrypt.org/directory|"

mkconf() {   # $1 dir, $2 domain, $3 fullchain path, $4 extra lines
    mkdir -p "$1"
    printf "Le_Domain='%s'\nLe_Alt='no'\nLe_Webroot='no,alpn'\nLe_TLSPort='8443'\nLe_HTTPPort='80'\nLe_API='https://acme-v02.api.letsencrypt.org/directory'\nLe_RealFullChainPath='%s'\nLe_ReloadCmd='__ACME_BASE64__START_ZG9ja2Vy__ACME_BASE64__END_'\n%s" "$2" "$3" "${4:-}" > "$1/$2.conf"
}

it "acme_domain_conf prefers the ECC directory and falls back to RSA"
reset_acme
mkconf "$ACME_HOME/ex.test" ex.test "$APP_DIR/ssl/fullchain.crt"
assert_eq "$(acme_domain_conf ex.test)" "$ACME_HOME/ex.test/ex.test.conf"
mkconf "$ACME_HOME/ex.test_ecc" ex.test "$APP_DIR/ssl/fullchain.crt"
assert_eq "$(acme_domain_conf ex.test)" "$ACME_HOME/ex.test_ecc/ex.test.conf"

it "with both RSA and ECC present the one that is ours wins"
mkconf "$ACME_HOME/ex.test_ecc" ex.test "/somewhere/else/fullchain.crt"
assert_eq "$(acme_domain_conf ex.test)" "$ACME_HOME/ex.test/ex.test.conf"

it "acme_ecc_flag is --ecc only for *_ecc directories"
assert_eq "$(acme_ecc_flag "$ACME_HOME/ex.test_ecc/ex.test.conf")|$(acme_ecc_flag "$ACME_HOME/ex.test/ex.test.conf")" "--ecc|"

it "a conf is ours only for the right domain, path and a single name"
reset_acme
mkconf "$ACME_HOME/ex.test_ecc" ex.test "$APP_DIR/ssl/fullchain.crt"
c="$ACME_HOME/ex.test_ecc/ex.test.conf"
acme_conf_is_ours "$c" ex.test; r1=$?
acme_conf_is_ours "$c" other.test; r2=$?
sed -i "s|^Le_Alt=.*|Le_Alt='www.ex.test'|" "$c"; acme_conf_is_ours "$c" ex.test; r3=$?
sed -i "s|^Le_Alt=.*|Le_Alt='no'|; s|^Le_RealFullChainPath=.*|Le_RealFullChainPath='/etc/certbot/fullchain.crt'|" "$c"; acme_conf_is_ours "$c" ex.test; r4=$?
sed -i "s|^Le_RealFullChainPath=.*|Le_RealFullChainPath='$SHARED_SSL_BASE/ex.test/fullchain.crt'|" "$c"; acme_conf_is_ours "$c" ex.test; r5=$?
assert_eq "$r1$r2$r3$r4$r5" "01110"

it "acme_conf_set_webroot rewrites the webroot, drops the ALPN/port lines and keeps the rest byte-identical"
mkconf "$ACME_HOME/ex.test_ecc" ex.test "$APP_DIR/ssl/fullchain.crt"
cp "$c" "$SANDBOX/conf.before"
acme_conf_set_webroot "$c" "$HTML_DIR"
expected=$(grep -v "^Le_Webroot=\|^Le_TLSPort=\|^Le_HTTPPort=" "$SANDBOX/conf.before"; echo "Le_Webroot='$HTML_DIR'")
assert_eq "$(grep -v "^Le_Webroot=" "$c")" "$(grep -v "^Le_Webroot=" <<<"$expected")"
assert_contains "$(cat "$c")" "Le_Webroot='$HTML_DIR'"
assert_not_contains "$(cat "$c")" "Le_TLSPort"
assert_contains "$(cat "$c")" "Le_ReloadCmd='__ACME_BASE64__START_ZG9ja2Vy__ACME_BASE64__END_'"

it "acme_conf_set_webroot leaves mode 600 and rejects unsafe webroots"
assert_eq "$(stat -c %a "$c")" "600"
acme_conf_set_webroot "$c" "/tmp/a b"; r1=$?
acme_conf_set_webroot "$c" "relative"; r2=$?
assert_eq "$r1$r2" "11"

# --- T6: bootstrap certificate --------------------------------------------------
it "the bootstrap certificate is O=selfsteal-bootstrap, CN=domain, key 600"
reset_acme
write_bootstrap_cert "$SANDBOX/cert" ex.test
assert_contains "$(openssl x509 -in "$SANDBOX/cert/fullchain.crt" -noout -subject)" "selfsteal-bootstrap"
assert_contains "$(openssl x509 -in "$SANDBOX/cert/fullchain.crt" -noout -subject)" "CN=ex.test"
assert_eq "$(stat -c %a "$SANDBOX/cert/private.key")" "600"

it "is_bootstrap_cert tells the bootstrap certificate from a real one"
is_bootstrap_cert "$SANDBOX/cert/fullchain.crt"; r1=$?
is_bootstrap_cert "$REAL_DIR/fullchain.crt"; r2=$?
assert_eq "$r1$r2" "01"

it "a still-valid non-bootstrap certificate for the domain is left untouched"
mkdir -p "$SANDBOX/cert2"; cp "$REAL_DIR/fullchain.crt" "$REAL_DIR/private.key" "$SANDBOX/cert2/"
before=$(hash_of "$SANDBOX/cert2/fullchain.crt")$(hash_of "$SANDBOX/cert2/private.key")
write_bootstrap_cert "$SANDBOX/cert2" ex.test
assert_eq "$(hash_of "$SANDBOX/cert2/fullchain.crt")$(hash_of "$SANDBOX/cert2/private.key")" "$before"

it "a certificate for another domain is replaced by a bootstrap one"
write_bootstrap_cert "$SANDBOX/cert2" other.example
assert_eq "$(is_bootstrap_cert "$SANDBOX/cert2/fullchain.crt" && echo bootstrap)" "bootstrap"

# --- T5: preflight -------------------------------------------------------------
it "a failing port-80 probe aborts before acme.sh runs and removes the probe"
reset_acme; CURL_MODE=fail
issue_ssl_certificate ex.test "$SANDBOX/cert" "RELOAD" >/dev/null 2>&1; rc=$?
assert_eq "$rc/$(wc -c < "$ACME_LOG" | tr -d ' ')/$(ls "$HTML_DIR/.well-known/acme-challenge" | wc -l | tr -d ' ')" "1/0/0"

it "a working probe passes and removes its token too"
reset_acme
acme_http01_preflight ex.test; rc=$?
assert_eq "$rc/$(ls "$HTML_DIR/.well-known/acme-challenge" | wc -l | tr -d ' ')" "0/0"

# --- T2/T3/T4: issue flow ------------------------------------------------------
it "issue then install-cert with the webroot, CA, ECC flag and reload command"
reset_acme
issue_ssl_certificate ex.test "$SANDBOX/cert" "RELOAD CMD"; rc=$?
assert_eq "$rc" "0"
assert_contains "$(cat "$ACME_LOG")" "--issue --webroot $HTML_DIR -d ex.test --server letsencrypt"
assert_contains "$(cat "$ACME_LOG")" "--install-cert -d ex.test --ecc --key-file $SANDBOX/cert/private.key --fullchain-file $SANDBOX/cert/fullchain.crt --reloadcmd RELOAD CMD"

it "a fresh issue does not force"
assert_not_contains "$(grep -- '--issue' "$ACME_LOG")" "--force"

it "issue exit code 2 (still valid) installs the existing certificate"
reset_acme
mkconf "$ACME_HOME/ex.test_ecc" ex.test "$APP_DIR/ssl/fullchain.crt"
ACME_ISSUE_RC=2
issue_ssl_certificate ex.test "$SANDBOX/cert" "R"; rc=$?
assert_eq "$rc" "0"
assert_contains "$(cat "$ACME_LOG")" "--install-cert -d ex.test --ecc"

it "an issue failure returns 1 and never installs"
reset_acme; ACME_ISSUE_RC=1
issue_ssl_certificate ex.test "$SANDBOX/cert" "R" >/dev/null 2>&1; rc=$?
assert_eq "$rc" "1"
assert_not_contains "$(cat "$ACME_LOG")" "--install-cert"

it "a conf of ours with another webroot is pointed at the current webroot before issuing"
reset_acme
mkconf "$ACME_HOME/ex.test_ecc" ex.test "$APP_DIR/ssl/fullchain.crt"
sed -i "s|^Le_API=.*|Le_API='https://acme-v02.api.letsencrypt.org/directory'|" "$ACME_HOME/ex.test_ecc/ex.test.conf"
issue_ssl_certificate ex.test "$SANDBOX/cert" "R" >/dev/null 2>&1
assert_contains "$(cat "$ACME_HOME/ex.test_ecc/ex.test.conf")" "Le_Webroot='$HTML_DIR'"
assert_not_contains "$(cat "$ACME_HOME/ex.test_ecc/ex.test.conf")" "Le_TLSPort"

it "a staging certificate is force re-issued against production"
reset_acme
mkconf "$ACME_HOME/ex.test_ecc" ex.test "$APP_DIR/ssl/fullchain.crt"
sed -i "s|^Le_API=.*|Le_API='https://acme-staging-v02.api.letsencrypt.org/directory'|" "$ACME_HOME/ex.test_ecc/ex.test.conf"
issue_ssl_certificate ex.test "$SANDBOX/cert" "R" >/dev/null 2>&1
assert_contains "$(grep -- '--issue' "$ACME_LOG")" "--force"

it "a matching CA is not forced"
reset_acme
mkconf "$ACME_HOME/ex.test_ecc" ex.test "$APP_DIR/ssl/fullchain.crt"
issue_ssl_certificate ex.test "$SANDBOX/cert" "R" >/dev/null 2>&1
assert_not_contains "$(grep -- '--issue' "$ACME_LOG")" "--force"

it "a foreign acme.sh certificate is not taken over without --force"
reset_acme; FORCE_MODE=false
mkconf "$ACME_HOME/ex.test_ecc" ex.test "/etc/other/fullchain.crt"
issue_ssl_certificate ex.test "$SANDBOX/cert" "R" >/dev/null 2>&1; rc=$?
assert_eq "$rc/$(wc -c < "$ACME_LOG" | tr -d ' ')" "1/0"
FORCE_MODE=true

it "a failed reload command (files installed) restarts the web container and still succeeds"
reset_acme; ACME_INSTALL_RC=1
issue_ssl_certificate ex.test "$SANDBOX/cert" "R" >/dev/null 2>&1; rc=$?
assert_eq "$rc" "0"
assert_contains "$(cat "$DOCKER_LOG")" "restart web-test"

it "an install failure that leaves only the bootstrap certificate fails"
reset_acme; ACME_INSTALL_RC=1
write_bootstrap_cert "$SANDBOX/cert" ex.test
sed() { command sed "$@"; }
cat > "$ACME_HOME/acme.sh.nocopy" <<'SHIM'
exit 1
SHIM
mv "$ACME_HOME/acme.sh" "$ACME_HOME/acme.sh.real"
cat > "$ACME_HOME/acme.sh" <<'SHIM'
#!/usr/bin/env bash
echo "$*" >> "$ACME_LOG"
case "$1" in
    --issue) mkdir -p "$ACME_HOME/ex.test_ecc"; printf "Le_Domain='ex.test'\nLe_Alt='no'\n" > "$ACME_HOME/ex.test_ecc/ex.test.conf"; exit 0 ;;
    --install-cert) exit 1 ;;
esac
SHIM
chmod +x "$ACME_HOME/acme.sh"
issue_ssl_certificate ex.test "$SANDBOX/cert" "R" >/dev/null 2>&1; rc=$?
assert_eq "$rc" "1"
mv "$ACME_HOME/acme.sh.real" "$ACME_HOME/acme.sh"; rm -f "$ACME_HOME/acme.sh.nocopy"
unset -f sed

it "the options are restored after issuing (set -e state of the caller is kept)"
reset_acme
case $- in *e*) had_e=1 ;; *) had_e=0 ;; esac
issue_ssl_certificate ex.test "$SANDBOX/cert" "R" >/dev/null 2>&1
case $- in *e*) now_e=1 ;; *) now_e=0 ;; esac
assert_eq "$had_e" "$now_e"

# --- install flow: failure handling (a)(b)(c) -----------------------------------
mkdir -p "$APP_DIR"
issue_fail() { return 1; }
issue_ok() { return 0; }
renewal_called() { grep -c "^renewal" "$SANDBOX/renewal.log" 2>/dev/null || true; }
setup_ssl_auto_renewal() { echo renewal >> "$SANDBOX/renewal.log"; return 0; }
real_issue=$(declare -f issue_ssl_certificate)

it "success installs the renewal job"
reset_acme; : > "$SANDBOX/renewal.log"
issue_ssl_certificate() { return 0; }
acme_obtain_certificate_after_start ex.test; rc=$?
assert_eq "$rc/$(renewal_called)" "0/1"

it "(a) a real certificate from an earlier install is kept and the install continues"
reset_acme; : > "$SANDBOX/renewal.log"
issue_ssl_certificate() { return 1; }
mkdir -p "$APP_DIR/ssl"; cp "$REAL_DIR/fullchain.crt" "$REAL_DIR/private.key" "$APP_DIR/ssl/"
WEB_SERVER=nginx EXTERNAL_CERT=false
acme_obtain_certificate_after_start ex.test; rc=$?
assert_eq "$rc/$(renewal_called)" "0/1"

it "(b) external-cert with only the bootstrap certificate stops the services and removes it"
reset_acme; : > "$SANDBOX/renewal.log"
WEB_SERVER=caddy EXTERNAL_CERT=true
rm -rf "${SHARED_SSL_BASE:?}"; mkdir -p "$APP_DIR"
printf 'services:\n  caddy:\n    volumes:\n      - %s/ex.test:/etc/caddy/ssl:ro\n' "$SHARED_SSL_BASE" > "$APP_DIR/docker-compose.yml"
write_bootstrap_cert "$SHARED_SSL_BASE/ex.test" ex.test
acme_obtain_certificate_after_start ex.test; rc=$?
assert_eq "$rc" "1"
assert_contains "$(cat "$DOCKER_LOG")" "compose down"
assert_eq "$([ -e "$SHARED_SSL_BASE/ex.test/fullchain.crt" ] && echo present || echo removed)" "removed"

it "(b) never deletes a real certificate it did not create"
reset_acme
write_bootstrap_cert "$SHARED_SSL_BASE/ex.test" ex.test
cp "$REAL_DIR/fullchain.crt" "$REAL_DIR/private.key" "$SHARED_SSL_BASE/ex.test/"
acme_obtain_certificate_after_start ex.test; rc=$?
assert_eq "$rc/$([ -s "$SHARED_SSL_BASE/ex.test/fullchain.crt" ] && echo kept)" "0/kept"

it "(c) standard Nginx with only the bootstrap certificate aborts without --force"
reset_acme; FORCE_MODE=false
WEB_SERVER=nginx EXTERNAL_CERT=false
rm -rf "${APP_DIR:?}/ssl"; write_bootstrap_cert "$APP_DIR/ssl" ex.test
acme_obtain_certificate_after_start ex.test; rc=$?
assert_eq "$rc" "1"
assert_contains "$(cat "$DOCKER_LOG")" "compose down"

it "(c) --force keeps running with the self-signed certificate"
reset_acme; FORCE_MODE=true
WEB_SERVER=nginx EXTERNAL_CERT=false
acme_obtain_certificate_after_start ex.test; rc=$?
assert_eq "$rc" "0"
assert_not_contains "$(cat "$DOCKER_LOG")" "compose down"
eval "$real_issue"

it "the reload command depends on the install type"
assert_contains "$(declare -f acme_obtain_certificate_after_start)" 'reload_cmd=$(external_cert_reload_cmd)'
assert_contains "$(declare -f acme_obtain_certificate_after_start)" 'reload_cmd=$(acme_reload_cmd)'

it "acme.sh managed means external-cert or Nginx without manual certificates"
WEB_SERVER=nginx EXTERNAL_CERT=false MANUAL_SSL_CERT=""; install_is_acme_managed; r1=$?
MANUAL_SSL_CERT=/x; install_is_acme_managed; r2=$?
WEB_SERVER=caddy EXTERNAL_CERT=false MANUAL_SSL_CERT=""; install_is_acme_managed; r3=$?
EXTERNAL_CERT=true; install_is_acme_managed; r4=$?
MANUAL_SSL_CERT=""; EXTERNAL_CERT=false
assert_eq "$r1$r2$r3$r4" "0110"

# --- T9: cron ------------------------------------------------------------------
NATIVE="0 0 * * * \"$ACME_HOME\"/acme.sh --cron --home \"$ACME_HOME\" > /dev/null"
seed_cron() {
    printf '%s\n' "0 3 * * * /usr/bin/certbot renew" "$1" "@daily /home/x/acme-backup.sh" > "$CRON_FILE"
}
unset -f setup_ssl_auto_renewal
eval "$(function_src setup_ssl_auto_renewal)"

it "an existing acme.sh cron job is not duplicated and other jobs stay"
reset_acme; seed_cron "$NATIVE"
setup_ssl_auto_renewal; rc=$?
assert_eq "$rc" "0"
assert_contains "$(cat "$CRON_FILE")" "/usr/bin/certbot renew"
assert_contains "$(cat "$CRON_FILE")" "@daily /home/x/acme-backup.sh"
assert_eq "$(grep -cF -- '--cron --home' "$CRON_FILE")" "1"
assert_not_contains "$(cat "$ACME_LOG")" "--install-cronjob"

it "without a native acme.sh line the cron job is installed through acme.sh"
reset_acme; seed_cron "# nothing"
setup_ssl_auto_renewal; rc=$?
assert_eq "$rc" "0"
assert_contains "$(cat "$ACME_LOG")" "--install-cronjob --home $ACME_HOME"
assert_eq "$(grep -cF -- '--cron --home' "$CRON_FILE")" "1"

it "a missing crontab is handled (no crontab for root)"
reset_acme
setup_ssl_auto_renewal; rc=$?
assert_eq "$rc/$(grep -cF -- '--cron --home' "$CRON_FILE")" "0/1"

# --- T7: Caddyfile structure ---------------------------------------------------
CF="$APP_DIR/Caddyfile"
http_block_depths() {   # prints "<depth> <line>" for every line inside the http:// domain site
    awk '
        /^http:\/\/\{\$SELF_STEAL_DOMAIN\} \{$/ { inside = 1; depth = 1; next }
        inside {
            line = $0
            o = gsub(/\{/, "{", line); c = gsub(/\}/, "}", line)
            if ($0 ~ /^\}$/ && depth == 1) { exit }
            d = depth
            if ($0 ~ /^[ \t]*\}/) d = depth - 1
            sub(/^[ \t]+/, "", $0)
            print d " " $0
            depth += o - c
        }
    ' "$1"
}

eval "$(awk '/^create_caddy_config\(\) \{/ { f = 1 } /^# Create Nginx configuration files/ { f = 0 } f { print }' "$SCRIPT_UNDER_TEST")"
HTML_DIR="$SANDBOX/html" VOLUME_PREFIX=caddy NODE_IP=203.0.113.9 CADDY_VERSION=2.11.4
TROJAN_FALLBACK=false ENABLE_H3=false
openssl req -x509 -nodes -days 2 -newkey rsa:2048 -keyout "$SANDBOX/m.key" -out "$SANDBOX/m.crt" -subj "/CN=example.com" >/dev/null 2>&1
render_caddy() {   # $1 content, $2 ssl (auto|manual|external)
    APP_DIR="$SANDBOX/render-$1-$2"; rm -rf "$APP_DIR"; mkdir -p "$APP_DIR"
    CONTENT_MODE=$1 EXTERNAL_CERT=false MANUAL_SSL_CERT="" MANUAL_SSL_KEY=""
    case "$2" in
        manual) MANUAL_SSL_CERT="$SANDBOX/m.crt" MANUAL_SSL_KEY="$SANDBOX/m.key" ;;
        external) EXTERNAL_CERT=true ;;
    esac
    create_caddy_config example.com 9443 >/dev/null 2>&1
    EXTERNAL_CERT=false MANUAL_SSL_CERT="" MANUAL_SSL_KEY=""
}
render_caddy template external
tpl_ext="$APP_DIR/Caddyfile"; tpl_ext_depths=$(http_block_depths "$tpl_ext")
render_caddy api-stub external
stub_ext="$APP_DIR/Caddyfile"; stub_ext_depths=$(http_block_depths "$stub_ext")

it "external template: the ACME handle comes before the redirect handle"
acme_line=$(printf '%s\n' "$tpl_ext_depths" | grep -n 'handle /.well-known/acme-challenge/\* {' | head -1 | cut -d: -f1)
redir_handle=$(printf '%s\n' "$tpl_ext_depths" | grep -n '^1 handle {' | head -1 | cut -d: -f1)
assert_eq "$([ -n "$acme_line" ] && [ -n "$redir_handle" ] && [ "$acme_line" -lt "$redir_handle" ] && echo ordered)" "ordered"

it "external template: redir only inside a handle (depth 2), site-level log stays at depth 1"
assert_contains "$tpl_ext_depths" "2 redir https://{\$SELF_STEAL_DOMAIN}{uri} permanent"
assert_eq "$(printf '%s\n' "$tpl_ext_depths" | grep -c '^1 redir' || true)" "0"
assert_contains "$tpl_ext_depths" "1 log {"
assert_contains "$tpl_ext_depths" "2 root * /var/www/html"

it "external api-stub: ACME handle first, the redirect only inside a handle, log off at site level"
acme_line=$(printf '%s\n' "$stub_ext_depths" | grep -n 'handle /.well-known/acme-challenge/\* {' | head -1 | cut -d: -f1)
stub_handle=$(printf '%s\n' "$stub_ext_depths" | grep -n '^1 handle {' | head -1 | cut -d: -f1)
assert_eq "$([ -n "$acme_line" ] && [ -n "$stub_handle" ] && [ "$acme_line" -lt "$stub_handle" ] && echo ordered)" "ordered"
assert_eq "$(printf '%s\n' "$stub_ext_depths" | grep -c '^1 \(respond\|redir\)' || true)" "0"
assert_contains "$stub_ext_depths" "2 redir https://{\$SELF_STEAL_DOMAIN}{uri} permanent"
assert_not_contains "$stub_ext_depths" "401"
assert_contains "$stub_ext_depths" "1 log off"

it "the ACME route rewrite touches only the domain site: the :80 catch-all keeps its plain redirect"
for cf in "$tpl_ext" "$stub_ext"; do
    catchall=$(sed -n '/^:80 {/,/^}/p' "$cf")
    assert_contains "$catchall" "	redir https://{host}{uri} permanent"
    assert_not_contains "$catchall" "acme-challenge"
    assert_not_contains "$catchall" "handle"
done

it "no :80 site of any Caddyfile answers 204 or 401 (templates and stub, auto/manual/external SSL)"
for combo in "template auto" "template manual" "template external" "api-stub auto" "api-stub manual" "api-stub external"; do
    set -- $combo; render_caddy "$1" "$2"
    cf="$APP_DIR/Caddyfile"
    port80=$(sed -n '/^:80 {/,/^}/p' "$cf"; sed -n '/^http:\/\/{\$SELF_STEAL_DOMAIN} {/,/^}/p' "$cf")
    assert_contains "$port80" "redir https://{host}{uri} permanent"
    assert_contains "$port80" "redir @nohost https://{\$SELF_STEAL_DOMAIN}{uri} permanent"
    assert_contains "$port80" "redir https://{\$SELF_STEAL_DOMAIN}{uri} permanent"
    assert_not_contains "$port80" "respond"
    assert_not_contains "$port80" "401"
done

it "the template :{\$SELF_STEAL_PORT} catch-all still answers 204"
render_caddy template auto
assert_contains "$(sed -n '/^:{\$SELF_STEAL_PORT} {/,/^}/p' "$APP_DIR/Caddyfile")" "respond 204"

it "the external Caddyfiles still pin the shared certificate and stay valid in shape"
assert_contains "$(cat "$tpl_ext")" "tls /etc/caddy/ssl/fullchain.crt /etc/caddy/ssl/private.key"
assert_contains "$(cat "$stub_ext")" "tls /etc/caddy/ssl/fullchain.crt /etc/caddy/ssl/private.key"
assert_eq "$(grep -c '^http://{\$SELF_STEAL_DOMAIN} {' "$tpl_ext")" "1"

it "non-external Caddyfiles contain no ACME route"
for combo in "template auto" "template manual" "api-stub auto" "api-stub manual"; do
    set -- $combo; render_caddy "$1" "$2"
    printf '%s\n' "$(grep -c 'acme-challenge' "$APP_DIR/Caddyfile" || true)"
done > "$SANDBOX/acme-counts"
assert_eq "$(sort -u "$SANDBOX/acme-counts" | tr '\n' ' ')" "0 "

it "non-external Caddyfiles are byte-identical to the known render (3.1.0: port 80 redirects instead of 204/401)"
render_caddy template auto;  h1=$(hash_of "$APP_DIR/Caddyfile")
render_caddy template manual; h2=$(hash_of "$APP_DIR/Caddyfile")
render_caddy api-stub auto;  h3=$(hash_of "$APP_DIR/Caddyfile")
render_caddy api-stub manual; h4=$(hash_of "$APP_DIR/Caddyfile")
assert_eq "$h1 $h2 $h3 $h4" "f839e125b6d938944e6014d7bf61aa75a2032ba4efc23cfb53b483d8b83e1bb3 2ce7657bfeb9f3774d15939c09e15573ab5aec8c69dea9816fc1f1858507631e 0eb364b7d561e3c22912548c41b4daabecc624c03e7098ad7eee5a678d214058 0e82975f889082406244e1398dd53a794a8bd866e21802096eb6d00ddefb9ed6"

# --- create_caddy_config in external-cert mode ---------------------------------
it "external Caddy creation never calls acme.sh, writes the bootstrap certificate and mounts the shared dir"
: > "$ACME_LOG"
SHARED_SSL_BASE="$SANDBOX/shared-ssl2"
render_caddy template external
assert_eq "$(wc -c < "$ACME_LOG" | tr -d ' ')" "0"
assert_eq "$(is_bootstrap_cert "$SHARED_SSL_BASE/example.com/fullchain.crt" && echo bootstrap)" "bootstrap"
assert_contains "$(cat "$APP_DIR/docker-compose.yml")" "      - $SHARED_SSL_BASE/example.com:/etc/caddy/ssl:ro"
assert_eq "$(stat -c %a "$SHARED_SSL_BASE/example.com")/$(stat -c %a "$SHARED_SSL_BASE/example.com/private.key")" "750/600"

it "the Caddy .env records the external SSL mode and the persisted settings"
assert_contains "$(cat "$APP_DIR/.env")" "# SSL: External (acme.sh, shared with remnanode)"
assert_contains "$(cat "$APP_DIR/.env")" "# EXTERNAL_CERT=true"

it "a real certificate already in the shared dir survives a reinstall"
cp "$REAL_DIR/fullchain.crt" "$REAL_DIR/private.key" "$SHARED_SSL_BASE/example.com/"
cp "$REAL_DIR/fullchain.crt" "$SANDBOX/real.hash.crt"
sed -i 's/ex\.test/ex.test/' /dev/null
openssl req -x509 -nodes -days 30 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -keyout "$SHARED_SSL_BASE/example.com/private.key" -out "$SHARED_SSL_BASE/example.com/fullchain.crt" -subj "/O=Real/CN=example.com" -addext "subjectAltName=DNS:example.com" >/dev/null 2>&1
before=$(hash_of "$SHARED_SSL_BASE/example.com/fullchain.crt")
render_caddy template external
assert_eq "$(hash_of "$SHARED_SSL_BASE/example.com/fullchain.crt")" "$before"
SHARED_SSL_BASE="$SANDBOX/shared-ssl"

# --- T8: create_nginx_config ---------------------------------------------------
eval "$(awk '/^create_nginx_config\(\) \{/ { f = 1 } /^# ===== TESTABLE-BLOCK: acme-install-flow/ { f = 0 } f { print }' "$SCRIPT_UNDER_TEST")"
NGINX_VERSION=1.30.7-alpine SOCKET_PATH=/dev/shm/nginx.sock
render_nginx() {   # $1 content, $2 socket|tcp, $3 external true|false
    APP_DIR="$SANDBOX/nrender-$1-$2-$3"; rm -rf "$APP_DIR"; mkdir -p "$APP_DIR"
    CONTENT_MODE=$1 EXTERNAL_CERT=$3 MANUAL_SSL_CERT="" MANUAL_SSL_KEY="" TROJAN_FALLBACK=false
    USE_SOCKET=false; [ "$2" = socket ] && USE_SOCKET=true
    : > "$ACME_LOG"
    create_nginx_config example.com 9443 >"$SANDBOX/nginx.out" 2>&1
}
for content in template api-stub; do
    for mode in socket tcp; do
        for ext in false true; do
            render_nginx "$content" "$mode" "$ext"
            conf="$APP_DIR/conf.d/selfsteal.conf"
            label="nginx $content/$mode/external=$ext"

            it "$label: the ACME location uses ^~, the webroot, no file cache and comes before location /"
            acme_ln=$(grep -n 'location \^~ /.well-known/acme-challenge/ {' "$conf" | head -1 | cut -d: -f1)
            root_ln=$(grep -n '^    location / {' "$conf" | head -1 | cut -d: -f1)
            assert_eq "$([ -n "$acme_ln" ] && [ -n "$root_ln" ] && [ "$acme_ln" -lt "$root_ln" ] && echo ordered)" "ordered"
            assert_contains "$(sed -n "${acme_ln},$((acme_ln + 5))p" "$conf")" "root /var/www/html;"
            assert_contains "$(sed -n "${acme_ln},$((acme_ln + 5))p" "$conf")" "open_file_cache off;"

            it "$label: port 80 redirects to HTTPS (301) and never answers 204/401"
            http80=$(awk '/^server \{/ { n++ } n == 1 { print }' "$conf")
            assert_contains "$http80" "listen 80 default_server;"
            assert_contains "$http80" 'return 301 https://$host$request_uri;'
            assert_not_contains "$http80" "401"
            assert_not_contains "$http80" "204"

            it "$label: the webroot is mounted read-only, acme.sh is never called and a bootstrap certificate exists"
            assert_contains "$(cat "$APP_DIR/docker-compose.yml")" ":/var/www/html:ro"
            assert_eq "$(wc -c < "$ACME_LOG" | tr -d ' ')" "0"
            assert_eq "$(is_bootstrap_cert "$APP_DIR/ssl/fullchain.crt" && echo bootstrap)" "bootstrap"

            if [ "$ext" = true ]; then
                it "$label: the external mode is recorded"
                assert_contains "$(cat "$APP_DIR/.env")" "# EXTERNAL_CERT=true"
                assert_contains "$(cat "$APP_DIR/.env")" "# SSL: External (acme.sh, shared with remnanode)"
            fi
        done
    done
done
EXTERNAL_CERT=false

# --- T10: reload commands ------------------------------------------------------
run_reload() { bash -c "$1" >/dev/null 2>&1; echo $?; }
CONTAINER_NAME=web-test REMNANODE_CONTAINER=remnanode

it "Caddy external reload: restarts Caddy, then remnanode when it exists"
WEB_SERVER=caddy; cmd=$(external_cert_reload_cmd); : > "$DOCKER_LOG"
STUB_INSPECT_RC=0 STUB_RESTART_FAIL_FOR=""
assert_eq "$(run_reload "$cmd")" "0"
assert_contains "$(cat "$DOCKER_LOG")" "restart web-test"
assert_contains "$(cat "$DOCKER_LOG")" "restart remnanode"

it "Caddy external reload: a missing remnanode container is fine"
: > "$DOCKER_LOG"; STUB_INSPECT_RC=1
assert_eq "$(run_reload "$cmd")" "0"
assert_not_contains "$(cat "$DOCKER_LOG")" "restart remnanode"

it "Caddy external reload: a failing restart of an existing remnanode is an error"
STUB_INSPECT_RC=0 STUB_RESTART_FAIL_FOR=remnanode
assert_eq "$([ "$(run_reload "$cmd")" != 0 ] && echo error)" "error"

it "Caddy external reload: a failing Caddy restart is an error"
STUB_RESTART_FAIL_FOR=web-test
assert_eq "$([ "$(run_reload "$cmd")" != 0 ] && echo error)" "error"
STUB_RESTART_FAIL_FOR=""

it "Nginx external reload: reloads in place and restarts remnanode"
WEB_SERVER=nginx; cmd=$(external_cert_reload_cmd); : > "$DOCKER_LOG"; STUB_EXEC_RC=0
assert_eq "$(run_reload "$cmd")" "0"
assert_contains "$(cat "$DOCKER_LOG")" "exec web-test nginx -s reload"
assert_not_contains "$(cat "$DOCKER_LOG")" "restart web-test"
assert_contains "$(cat "$DOCKER_LOG")" "restart remnanode"

it "Nginx external reload: falls back to a restart when the reload fails"
: > "$DOCKER_LOG"; STUB_EXEC_RC=1
assert_eq "$(run_reload "$cmd")" "0"
assert_contains "$(cat "$DOCKER_LOG")" "restart web-test"

it "Nginx external reload: a failed restart after a failed reload is an error"
STUB_RESTART_FAIL_FOR=web-test
assert_eq "$([ "$(run_reload "$cmd")" != 0 ] && echo error)" "error"
STUB_RESTART_FAIL_FOR="" STUB_EXEC_RC=0

it "Nginx standard reload: reload, else restart; never touches remnanode"
cmd=$(acme_reload_cmd); : > "$DOCKER_LOG"
assert_eq "$(run_reload "$cmd")" "0"
assert_not_contains "$(cat "$DOCKER_LOG")" "remnanode"
STUB_EXEC_RC=1 STUB_RESTART_FAIL_FOR=web-test
assert_eq "$([ "$(run_reload "$cmd")" != 0 ] && echo error)" "error"
STUB_EXEC_RC=0 STUB_RESTART_FAIL_FOR=""

it "no reload command ends in || true, and none uses caddy reload (admin is off)"
all_cmds="$(WEB_SERVER=caddy external_cert_reload_cmd)
$(WEB_SERVER=nginx external_cert_reload_cmd)
$(acme_reload_cmd)"
assert_not_contains "$all_cmds" "|| true"
assert_not_contains "$all_cmds" "caddy reload"
assert_eq "$(grep -v '^[[:space:]]*#' "$SCRIPT_UNDER_TEST" | grep -E 'reload(_cmd|cmd)' | grep -c 'caddy reload' || true)" "0"

# --- ssl directory helpers -----------------------------------------------------
APP_DIR="$SANDBOX/app"; mkdir -p "$APP_DIR"
WEB_SERVER=caddy
it "caddy_ssl_host_dir resolves ./ssl to the install dir"
printf 'services:\n  caddy:\n    volumes:\n      - ./ssl:/etc/caddy/ssl:ro\n' > "$APP_DIR/docker-compose.yml"
assert_eq "$(caddy_ssl_host_dir)" "$APP_DIR/ssl"

it "caddy_ssl_host_dir returns the shared dir of an external-cert install"
printf 'services:\n  caddy:\n    volumes:\n      - ./logs:/var/log/caddy\n      - /opt/remnawave/shared-ssl/x.example:/etc/caddy/ssl:ro\n' > "$APP_DIR/docker-compose.yml"
assert_eq "$(caddy_ssl_host_dir)" "/opt/remnawave/shared-ssl/x.example"

it "external_cert_installed is true for the shared dir and false for ./ssl"
SHARED_SSL_BASE=/opt/remnawave/shared-ssl
external_cert_installed; r1=$?
printf 'services:\n  caddy:\n    volumes:\n      - ./ssl:/etc/caddy/ssl:ro\n' > "$APP_DIR/docker-compose.yml"
external_cert_installed; r2=$?
assert_eq "$r1$r2" "01"
SHARED_SSL_BASE="$SANDBOX/shared-ssl"

it "caddy_ssl_host_dir falls back to ./ssl without a compose file"
rm -f "$APP_DIR/docker-compose.yml"
assert_eq "$(caddy_ssl_host_dir)" "$APP_DIR/ssl"

it "nginx remembers external-cert in .env"
WEB_SERVER=nginx
printf '# EXTERNAL_CERT=true\n' > "$APP_DIR/.env"
external_cert_installed; r1=$?
printf '# EXTERNAL_CERT=false\n' > "$APP_DIR/.env"
external_cert_installed; r2=$?
assert_eq "$r1$r2" "01"
rm -f "$APP_DIR/.env"

it "web_ssl_host_dir is the install ssl dir for nginx"
assert_eq "$(web_ssl_host_dir)" "$APP_DIR/ssl"
WEB_SERVER=caddy

it "the certificate readers use the mounted dir, not a hard-coded \$APP_DIR/ssl"
assert_contains "$(function_src find_domain_certificate_file)" 'web_ssl_host_dir'
assert_contains "$(function_src validate_caddyfile)" 'caddy_ssl_host_dir'
assert_contains "$(function_src reissue_caddy_cert)" 'external_cert_installed'

# --- remnanode hand-off --------------------------------------------------------
it "SHARED_SSL_BASE equals remnanode.sh's"
remnanode_base=$(grep -m1 '^SHARED_SSL_BASE=' "$REMNANODE_SCRIPT" | cut -d= -f2- | tr -d '"')
selfsteal_base=$(grep -m1 '^SHARED_SSL_BASE=' "$SCRIPT_UNDER_TEST" | sed 's/[[:space:]]*#.*//' | cut -d= -f2- | tr -d '"')
assert_eq "$selfsteal_base" "$remnanode_base"

it "the in-container mount target equals remnanode.sh's CERT_MOUNT_TARGET"
remnanode_target=$(grep -m1 '^CERT_MOUNT_TARGET=' "$REMNANODE_SCRIPT" | cut -d= -f2- | tr -d '"')
selfsteal_target=$(grep -m1 '^REMNANODE_CERT_MOUNT_TARGET=' "$SCRIPT_UNDER_TEST" | sed 's/[[:space:]]*#.*//' | cut -d= -f2- | tr -d '"')
assert_eq "$selfsteal_target" "$remnanode_target"

it "configure_remnanode_cert_volume prefers the remnanode CLI and prints the fallback command"
eval "$(function_src configure_remnanode_cert_volume)"
out=$(PATH="$SANDBOX/empty:$PATH" configure_remnanode_cert_volume /opt/remnawave/shared-ssl/x.example 2>&1)
assert_contains "$out" "sudo remnanode enable-cert-volume --cert-dir /opt/remnawave/shared-ssl/x.example"
assert_contains "$out" "/etc/ssl/selfsteal/fullchain.crt"
printf '#!/usr/bin/env bash\necho "cli $*" >> "%s"\n' "$SANDBOX/cli.log" > "$SANDBOX/bin/remnanode"; chmod +x "$SANDBOX/bin/remnanode"
configure_remnanode_cert_volume /opt/remnawave/shared-ssl/x.example >/dev/null 2>&1
assert_contains "$(cat "$SANDBOX/cli.log")" "cli enable-cert-volume --cert-dir /opt/remnawave/shared-ssl/x.example"

# =================================================================================
# RUN 2: force renew (T14), renew-ssl, F7/F8/F10 (T15-T17), uninstall (T18),
#        --acme-port (T19)
# =================================================================================
eval "$(extract_block acme-issue)"
eval "$(extract_block acme-install-flow)"
unset -f setup_ssl_auto_renewal; eval "$(function_src setup_ssl_auto_renewal)"
validate_caddyfile() { return "${VALIDATE_RC:-0}"; }
export VALIDATE_RC
log_warn_capture() { echo "$*" >> "$SANDBOX/warn.log"; }

NGINX_LOCATION='    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
        open_file_cache off;
    }'

mk_install() {   # $1 nginx|caddy, $2 extra .env lines
    APP_DIR="$SANDBOX/inst-$1"; HTML_DIR="$APP_DIR/html"
    rm -rf "$APP_DIR"; mkdir -p "$APP_DIR/ssl" "$HTML_DIR"
    CONTAINER_NAME=web-test
    reset_acme; WEB_SERVER=$1
    : > "$SANDBOX/warn.log"
    REMNANODE_CONTAINER=remnanode
    {
        printf 'SELF_STEAL_DOMAIN=ex.test\nSELF_STEAL_PORT=9443\n# SSL: ACME (Letsencrypt)\n'
        printf '# CONTENT_MODE=template\n# TROJAN_FALLBACK=false\n# TROJAN_FALLBACK_PORT=7077\n# EXTERNAL_CERT=false\n# ACME_SERVER=letsencrypt\n# REMNANODE_CONTAINER=node-custom\n'
        printf '%s' "${2:-}"
    } > "$APP_DIR/.env"
    printf 'services:\n  web:\n    volumes:\n      - %s:/var/www/html:ro\n' "$HTML_DIR" > "$APP_DIR/docker-compose.yml"
    if [ "$1" = nginx ]; then
        printf 'server {\n%s\n}\n' "$NGINX_LOCATION" > "$APP_DIR/nginx.conf"
    fi
}
owned_conf() {   # $1 dir, $2 domain, $3 fullchain
    mkconf "$1" "$2" "$3" "Le_Foo='bar'
"
}

# --- T14 (F2): force renew -------------------------------------------------------
mk_forced() {   # $1 external true|false
    mk_install nginx "$( [ "$1" = true ] && printf '# EXTERNAL_CERT=true\n' )"
    command sed -i "s/^# EXTERNAL_CERT=.*/# EXTERNAL_CERT=$1/" "$APP_DIR/.env"
    owned_conf "$ACME_HOME/ex.test_ecc" ex.test "$APP_DIR/ssl/fullchain.crt"
    acme_conf_set_webroot "$ACME_HOME/ex.test_ecc/ex.test.conf" "$HTML_DIR"
    cp "$REAL_DIR/fullchain.crt" "$APP_DIR/ssl/fullchain.crt"; cp "$REAL_DIR/private.key" "$APP_DIR/ssl/private.key"
}
it "force renew uses the saved acme.sh settings: --renew -d d --ecc --force, no --install-cert"
mk_forced true
acme_force_renew ex.test >/dev/null 2>&1; rc=$?
assert_eq "$rc/$(grep -v '^--install-cronjob' "$ACME_LOG" | head -3)" "0/--renew -d ex.test --ecc --force"
it "force renew never stops or recreates the web server"
assert_not_contains "$(cat "$DOCKER_LOG")" "compose"
assert_not_contains "$(cat "$DOCKER_LOG")" " stop"

it "force renew without an acme.sh conf falls back to a full issue with the real remnanode container name"
mk_forced true
rm -rf "$ACME_HOME/ex.test_ecc"
acme_force_renew ex.test >/dev/null 2>&1; rc=$?
assert_contains "$(cat "$ACME_LOG")" "--issue --webroot $HTML_DIR -d ex.test"
assert_contains "$(cat "$ACME_LOG")" "docker inspect node-custom"

it "force renew with only the bootstrap certificate issues instead of renewing"
mk_forced false
write_bootstrap_cert "$APP_DIR/ssl" ex.test
rm -f "$APP_DIR/ssl/fullchain.crt" "$APP_DIR/ssl/private.key"; write_bootstrap_cert "$APP_DIR/ssl" ex.test
acme_force_renew ex.test >/dev/null 2>&1
assert_not_contains "$(cat "$ACME_LOG")" "--renew"
assert_contains "$(cat "$ACME_LOG")" "--issue --webroot $HTML_DIR -d ex.test"

it "force renew refuses an invalid domain"
mk_forced false
acme_force_renew 'x;y' >/dev/null 2>&1; rc=$?
assert_eq "$rc/$(wc -c < "$ACME_LOG" | tr -d ' ')" "1/0"

it "force renew after a Caddy<->Nginx switch rewrites only Le_Webroot, keeps the rest byte-identical (mode 600)"
mk_forced true
acme_conf_set_webroot "$ACME_HOME/ex.test_ecc/ex.test.conf" "$SANDBOX/inst-other/html"
chmod 644 "$ACME_HOME/ex.test_ecc/ex.test.conf"
cp "$ACME_HOME/ex.test_ecc/ex.test.conf" "$SANDBOX/conf.orig"
command sed -e "s|^Le_Webroot=.*|Le_Webroot='$HTML_DIR'|" "$SANDBOX/conf.orig" > "$SANDBOX/conf.expected"
acme_force_renew ex.test >/dev/null 2>&1; rc=$?
assert_files_identical "$ACME_HOME/ex.test_ecc/ex.test.conf" "$SANDBOX/conf.expected"
assert_eq "$rc/$(stat -c %a "$ACME_HOME/ex.test_ecc/ex.test.conf")/$(grep -c '^Le_ReloadCmd=.__ACME_BASE64__START_ZG9ja2Vy__ACME_BASE64__END_.$' "$ACME_HOME/ex.test_ecc/ex.test.conf")" "0/600/1"
assert_contains "$(cat "$ACME_LOG")" "--renew -d ex.test --ecc --force"

it "force renew with the webroot already current leaves the conf untouched"
mk_forced true
h=$(hash_of "$ACME_HOME/ex.test_ecc/ex.test.conf")
acme_force_renew ex.test >/dev/null 2>&1; rc=$?
assert_eq "$rc/$(hash_of "$ACME_HOME/ex.test_ecc/ex.test.conf")" "0/$h"

it "an RSA-only conf (no _ecc directory) is renewed without --ecc and gets the current webroot"
mk_forced true
mv "$ACME_HOME/ex.test_ecc" "$ACME_HOME/ex.test"
acme_conf_set_webroot "$ACME_HOME/ex.test/ex.test.conf" "$SANDBOX/inst-other/html"
acme_force_renew ex.test >/dev/null 2>&1; rc=$?
assert_eq "$rc/$(acme_conf_value "$ACME_HOME/ex.test/ex.test.conf" Le_Webroot)/$(grep -v '^--install-cronjob' "$ACME_LOG" | head -1)" "0/$HTML_DIR/--renew -d ex.test --force"

it "a failing port-80 probe leaves the conf unchanged and force renew fails"
mk_forced true
acme_conf_set_webroot "$ACME_HOME/ex.test_ecc/ex.test.conf" "$SANDBOX/inst-other/html"
h=$(hash_of "$ACME_HOME/ex.test_ecc/ex.test.conf")
CURL_MODE=fail
acme_force_renew ex.test >/dev/null 2>&1; rc=$?
CURL_MODE=ok
assert_eq "$rc/$(hash_of "$ACME_HOME/ex.test_ecc/ex.test.conf")/$(grep -c -- '--renew' "$ACME_LOG" || true)" "1/$h/0"

# --- renew-ssl: webroot and acme.sh cron job -------------------------------------
eval "$(function_src renew_ssl_certificates)"
it "renew-ssl ensures the webroot, re-adds a missing acme.sh cron job and then runs acme.sh --cron"
mk_install nginx
rm -rf "$HTML_DIR/.well-known"; rm -f "$CRON_FILE"
renew_ssl_certificates >/dev/null 2>&1; rc=$?
assert_eq "$rc/$([ -d "$HTML_DIR/.well-known/acme-challenge" ] && echo webroot)/$(grep -cF -- '--cron --home' "$CRON_FILE")" "0/webroot/1"
assert_contains "$(cat "$ACME_LOG")" "--install-cronjob --home $ACME_HOME"
assert_eq "$(grep -v '^--install-cronjob' "$ACME_LOG" | tail -1)" "--cron --home $ACME_HOME"

it "renew-ssl with the cron job present does not install another one"
mk_install nginx
printf '%s\n' "$NATIVE" > "$CRON_FILE"
renew_ssl_certificates >/dev/null 2>&1; rc=$?
assert_eq "$rc/$(grep -cF -- '--cron --home' "$CRON_FILE")" "0/1"
assert_not_contains "$(cat "$ACME_LOG")" "--install-cronjob"

it "renew-ssl skips everything when acme.sh is not installed"
mk_install nginx
mv "$ACME_HOME/acme.sh" "$ACME_HOME/acme.sh.off"
renew_ssl_certificates >/dev/null 2>&1; rc=$?
mv "$ACME_HOME/acme.sh.off" "$ACME_HOME/acme.sh"
assert_eq "$rc/$([ -d "$HTML_DIR/.well-known" ] && echo created || echo none)" "1/none"

# --- T15 (F7): staging is not carried over silently ------------------------------
it "a previous staging CA becomes production with a warning"
mk_install nginx; command sed -i 's/^# ACME_SERVER=.*/# ACME_SERVER=letsencrypt_test/' "$APP_DIR/.env"
log_warning() { log_warn_capture "$@"; }
ACME_SERVER=letsencrypt ACME_SERVER_EXPLICIT=false
apply_previous_install_settings "$APP_DIR/.env"
log_warning() { :; }
assert_eq "$ACME_SERVER|$PREV_ACME_SERVER" "letsencrypt|letsencrypt_test"
assert_contains "$(cat "$SANDBOX/warn.log")" "STAGING"

it "an explicit --staging keeps staging (no warning)"
: > "$SANDBOX/warn.log"; log_warning() { log_warn_capture "$@"; }
ACME_SERVER=letsencrypt_test ACME_SERVER_EXPLICIT=true
apply_previous_install_settings "$APP_DIR/.env"
log_warning() { :; }
assert_eq "$ACME_SERVER/$(wc -c < "$SANDBOX/warn.log" | tr -d ' ')" "letsencrypt_test/0"
ACME_SERVER_EXPLICIT=false ACME_SERVER=letsencrypt

it "read-only users of the settings (renew, forced renew) keep the installed CA"
ACME_SERVER=letsencrypt; apply_previous_install_settings "$APP_DIR/.env" keep-ca
assert_eq "$ACME_SERVER" "letsencrypt_test"
ACME_SERVER=letsencrypt

# --- T16 (F8): domain validation -------------------------------------------------
it "is_valid_domain accepts host names and rejects path/shell characters, uppercase, junk"
ok=""; for d in ex.test reality.example.com a-b.c1.example.org xn--e1afmkfd.example.com; do is_valid_domain "$d" && ok="${ok}1" || ok="${ok}0"; done
bad=""; for d in "" a/../b "x;y" 'a b' A.example.com -a.example.com a..example.com example example.c0m '$(id).example.com' "$(printf 'a%.0s' $(seq 1 64)).example.com"; do is_valid_domain "$d" && bad="${bad}1" || bad="${bad}0"; done
assert_eq "$ok/$bad" "1111/00000000000"

it "--domain with a path or shell metacharacters exits 1; a valid domain passes"
bash "$SCRIPT_UNDER_TEST" --domain 'a/../b' help >/dev/null 2>&1; r1=$?
bash "$SCRIPT_UNDER_TEST" --domain 'x;y' help >/dev/null 2>&1; r2=$?
bash "$SCRIPT_UNDER_TEST" --domain='a/../b' help >/dev/null 2>&1; r3=$?
bash "$SCRIPT_UNDER_TEST" --domain=ok.example.com help >/dev/null 2>&1; r4=$?
bash "$SCRIPT_UNDER_TEST" --domain Ok.Example.com help >/dev/null 2>&1; r5=$?
assert_eq "$r1$r2$r3$r4$r5" "11100"

it "an invalid SELF_STEAL_DOMAIN in .env is refused by read_install_domain and renew"
mk_install nginx
printf 'SELF_STEAL_DOMAIN=../../etc\n' > "$APP_DIR/.env"
owned_conf "$ACME_HOME/ex.test_ecc" ex.test "$APP_DIR/ssl/fullchain.crt"
h=$(hash_of "$ACME_HOME/ex.test_ecc/ex.test.conf")
read_install_domain >/dev/null 2>&1; r1=$?
acme_force_renew '../../etc' >/dev/null 2>&1; r2=$?
assert_eq "$r1$r2/$(hash_of "$ACME_HOME/ex.test_ecc/ex.test.conf")" "11/$h"
assert_not_contains "$(declare -f renew_ssl_command 2>/dev/null; function_src renew_ssl_command)" 'grep "SELF_STEAL_DOMAIN='
assert_not_contains "$(function_src uninstall_command)" 'grep "SELF_STEAL_DOMAIN='

# --- T17 (F10): SSL option conflicts -------------------------------------------
it "only one of --ssl-cert/--ssl-key is an error"
MANUAL_SSL_CERT=/a MANUAL_SSL_KEY="" EXTERNAL_CERT=false EXTERNAL_CERT_EXPLICIT=false
resolve_ssl_option_conflicts >/dev/null 2>&1; r1=$?
MANUAL_SSL_CERT="" MANUAL_SSL_KEY=/b
resolve_ssl_option_conflicts >/dev/null 2>&1; r2=$?
assert_eq "$r1$r2" "11"

it "explicit --external-cert with --ssl-cert/--ssl-key is an error"
MANUAL_SSL_CERT=/a MANUAL_SSL_KEY=/b EXTERNAL_CERT=true EXTERNAL_CERT_EXPLICIT=true
resolve_ssl_option_conflicts >/dev/null 2>&1
assert_eq "$?" "1"

it "a remembered external-cert mode yields to manual certificate flags"
MANUAL_SSL_CERT=/a MANUAL_SSL_KEY=/b EXTERNAL_CERT=true EXTERNAL_CERT_EXPLICIT=false
resolve_ssl_option_conflicts >/dev/null 2>&1; rc=$?
assert_eq "$rc/$EXTERNAL_CERT" "0/false"
MANUAL_SSL_CERT="" MANUAL_SSL_KEY="" EXTERNAL_CERT=false EXTERNAL_CERT_EXPLICIT=false

it "install_command resolves the conflicts before it removes anything"
inst_src=$(function_src install_command)
l_res=$(printf '%s\n' "$inst_src" | grep -n 'resolve_ssl_option_conflicts' | head -1 | cut -d: -f1)
l_rm=$(printf '%s\n' "$inst_src" | grep -n 'rm -rf "\$remove_dir"' | head -1 | cut -d: -f1)
assert_eq "$([ -n "$l_res" ] && [ -n "$l_rm" ] && [ "$l_res" -lt "$l_rm" ] && echo before)" "before"

# --- T18: uninstall --------------------------------------------------------------
eval "$(function_src uninstall_command)"
check_running_as_root() { :; }
stop_services() { :; }
APP_NAME=selfsteal-test
unset -f show_ssl_certificate_info 2>/dev/null
detect_existing_installation() { DETECT_SEEN="$WEB_SERVER"; }   # records the reset default
it "uninstall removes the domain from acme.sh (--remove -d d --ecc) and leaves the crontab alone"
mk_install nginx '# EXTERNAL_CERT=true
'
command sed -i 's/^# EXTERNAL_CERT=.*/# EXTERNAL_CERT=true/' "$APP_DIR/.env"
owned_conf "$ACME_HOME/ex.test_ecc" ex.test "$APP_DIR/ssl/fullchain.crt"
printf '%s\n' "0 3 * * * /usr/bin/certbot renew" "@daily /home/x/acme-backup.sh" "$NATIVE" > "$CRON_FILE"
out=$(uninstall_command <<< "y" 2>&1)
assert_contains "$(cat "$ACME_LOG")" "--remove -d ex.test --ecc"
assert_eq "$(grep -c . "$CRON_FILE")" "3"
it "uninstall (Nginx external) warns that \$APP_DIR/ssl, mounted into remnanode, is deleted (F5)"
assert_contains "$out" "$APP_DIR/ssl is mounted into node-custom at /etc/ssl/selfsteal"
assert_contains "$out" "DELETED"
it "the install directory is gone after the uninstall"
assert_file_missing "$APP_DIR"

it "uninstall of a standard Nginx has no remnanode mount warning but still removes the acme.sh entry"
mk_install nginx
owned_conf "$ACME_HOME/ex.test_ecc" ex.test "$APP_DIR/ssl/fullchain.crt"
out=$(uninstall_command <<< "y" 2>&1)
assert_not_contains "$out" "mounted into"
assert_contains "$(cat "$ACME_LOG")" "--remove -d ex.test --ecc"

it "uninstall never removes a manual-SSL install's or a foreign acme.sh entry"
mk_install nginx
printf 'SELF_STEAL_DOMAIN=ex.test\n# SSL: Manual (wildcard certificate)\n' > "$APP_DIR/.env"
owned_conf "$ACME_HOME/ex.test_ecc" ex.test "$APP_DIR/ssl/fullchain.crt"
uninstall_command <<< "y" >/dev/null 2>&1
r1=$(grep -c -- '--remove' "$ACME_LOG" || true)
mk_install nginx
owned_conf "$ACME_HOME/ex.test_ecc" ex.test "/somewhere/else/fullchain.crt"
uninstall_command <<< "y" >/dev/null 2>&1
r2=$(grep -c -- '--remove' "$ACME_LOG" || true)
assert_eq "$r1$r2" "00"

it "answering no keeps everything"
mk_install nginx
owned_conf "$ACME_HOME/ex.test_ecc" ex.test "$APP_DIR/ssl/fullchain.crt"
uninstall_command <<< "n" >/dev/null 2>&1
assert_eq "$([ -d "$APP_DIR" ] && echo kept)/$(grep -c -- '--remove' "$ACME_LOG" || true)" "kept/0"

it "uninstalling Caddy from the menu forgets it: the target goes back to the default (Nginx)"
mk_install caddy; WEB_SERVER_EXPLICIT=false DETECT_SEEN=""
uninstall_command <<< "y" >/dev/null 2>&1
assert_eq "$WEB_SERVER/$DETECT_SEEN" "nginx/nginx"
it "a server chosen by flag stays selected after the uninstall"
mk_install caddy; WEB_SERVER_EXPLICIT=true DETECT_SEEN=""
uninstall_command <<< "y" >/dev/null 2>&1
assert_eq "$WEB_SERVER/$DETECT_SEEN" "caddy/"
WEB_SERVER_EXPLICIT=false

# --- T19: --acme-port ------------------------------------------------------------
it "--acme-port=8443 (and the two-word form) is accepted with a deprecation warning, help says deprecated"
out=$(bash "$SCRIPT_UNDER_TEST" --acme-port=8443 help 2>&1); r1=$?
out2=$(bash "$SCRIPT_UNDER_TEST" --acme-port 8443 help 2>&1); r2=$?
assert_eq "$r1$r2" "00"
assert_not_contains "$out$out2" "Unknown option"
assert_contains "$out" "ignored: certificates use HTTP-01 on port 80"
assert_contains "$out2" "Deprecated, ignored"

it "acme-migrate is gone: not dispatched, not in help, no trace in the script"
out=$(bash "$SCRIPT_UNDER_TEST" acme-migrate </dev/null 2>&1); rc=$?
assert_eq "$rc" "1"
assert_contains "$out" "Unknown command: acme-migrate"
assert_not_contains "$(bash "$SCRIPT_UNDER_TEST" help 2>&1)" "acme-migrate"
assert_eq "$(grep -cE 'acme.migrate|LEGACY_REDIRECT' "$SCRIPT_UNDER_TEST" || true)" "0"

it "no TODO(run2) marker is left"
assert_eq "$(grep -c 'TODO(run2)' "$SCRIPT_UNDER_TEST" || true)" "0"

# --- flags ---------------------------------------------------------------------
it "unsafe --remnanode-container / --acme-server values are rejected"
bash "$SCRIPT_UNDER_TEST" --remnanode-container='a;b' help >/dev/null 2>&1; r1=$?
bash "$SCRIPT_UNDER_TEST" --remnanode-container >/dev/null 2>&1; r2=$?
bash "$SCRIPT_UNDER_TEST" --acme-server='x y' help >/dev/null 2>&1; r3=$?
bash "$SCRIPT_UNDER_TEST" --acme-server >/dev/null 2>&1; r4=$?
assert_eq "$r1$r2$r3$r4" "1111"

it "the external-cert flags are accepted and documented"
out=$(bash "$SCRIPT_UNDER_TEST" --external-cert --staging --remnanode-container node1 --acme-server letsencrypt_test help 2>&1)
assert_not_contains "$out" "Unknown option"
assert_contains "$out" "--external-cert"
assert_contains "$out" "--remnanode-container"
assert_contains "$out" "--staging"
assert_contains "$out" "--acme-server"

finish_suite
