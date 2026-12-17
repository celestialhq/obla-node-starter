#!/usr/bin/env bash
# Exercise the API stub content mode and the trojan plain-HTTP fallback in selfsteal.sh.
# The Caddyfile/nginx writers are loaded from their TESTABLE-BLOCK markers.
# shellcheck disable=SC2034
SCRIPT_UNDER_TEST="$(cd "$(dirname "$0")/.." && pwd)/selfsteal.sh"
. "$(cd "$(dirname "$0")" && pwd)/lib/harness.sh"
SCRIPT_UNDER_TEST="$REPO_ROOT/selfsteal.sh"
SUITE_NAME="selfsteal-content"

# Globals and helper under test, taken straight from the script
eval "$(awk '/^API_STUB_BODY=/ { print }' "$SCRIPT_UNDER_TEST")"
eval "$(awk '/^(CONTENT_MODE|TROJAN_FALLBACK|TROJAN_FALLBACK_PORT|EXTERNAL_CERT|ACME_SERVER|REMNANODE_CONTAINER)=/ { print }' "$SCRIPT_UNDER_TEST")"
CONTENT_MODE_EXPLICIT=false TROJAN_FALLBACK_EXPLICIT=false EXTERNAL_CERT_EXPLICIT=false
ACME_SERVER_EXPLICIT=false REMNANODE_CONTAINER_EXPLICIT=false
load_blocks caddy-api-stub trojan-fallback install-settings

log_success() { :; }
log_error() { :; }
log_info() { :; }
log_warning() { :; }
create_dir_safe() { mkdir -p "$1"; }

setup_sandbox
APP_DIR="$SANDBOX/app"
mkdir -p "$APP_DIR"
trap teardown_sandbox EXIT

BODY='{"error":"unauthorized","message":"missing or invalid credentials"}'
CF="$APP_DIR/Caddyfile"
count() { grep -c -- "$2" "$1" || true; }

echo "== $SUITE_NAME =="

# --- api-stub Caddyfile --------------------------------------------------------
CONTENT_MODE=api-stub TROJAN_FALLBACK=false
write_api_stub_caddyfile false
caddyfile=$(cat "$CF")

it "api-stub Caddyfile keeps the upstream global block (admin off)"
assert_contains "$caddyfile" "	admin off"

it "api-stub Caddyfile keeps the __CADDY_PROTOCOLS__ placeholder"
assert_contains "$caddyfile" "protocols __CADDY_PROTOCOLS__"

it "api-stub Caddyfile keeps proxy_protocol and the access log block"
assert_contains "$caddyfile" "proxy_protocol {"
assert_contains "$caddyfile" "output file /var/log/caddy/access.log"

it "api-stub Caddyfile answers 401 only in the HTTPS and internal-port site blocks"
assert_eq "$(count "$CF" 'respond `'"$BODY"'` 401')" "2"

it "api-stub Caddyfile sets Content-Type application/json in each 401 block"
assert_eq "$(count "$CF" 'header Content-Type application/json')" "2"

it "api-stub Caddyfile redirects the domain HTTP site to HTTPS (301) at site level, log off kept"
http_site=$(sed -n '/^http:\/\/{\$SELF_STEAL_DOMAIN} {/,/^}/p' "$CF")
assert_contains "$http_site" '	redir https://{$SELF_STEAL_DOMAIN}{uri} permanent'
assert_contains "$http_site" "	log off"
assert_not_contains "$http_site" "respond"
assert_not_contains "$http_site" "handle"

it "api-stub Caddyfile :80 catch-all redirects to HTTPS on the requested host, no 401/204"
catchall=$(sed -n '/^:80 {/,/^}/p' "$CF")
assert_contains "$catchall" '	redir https://{host}{uri} permanent'
assert_contains "$catchall" "	log off"
assert_not_contains "$catchall" "respond"

it "api-stub Caddyfile keeps the 401 on the HTTPS site and the internal-port site"
https_site=$(sed -n '/^https:\/\/{\$SELF_STEAL_DOMAIN} {/,/^}/p' "$CF")
port_site=$(sed -n '/^:{\$SELF_STEAL_PORT} {/,/^}/p' "$CF")
assert_contains "$https_site" "401"
assert_contains "$port_site" "401"

it "api-stub Caddyfile with the ACME webroot keeps the ACME handle ahead of the redirect handle"
write_api_stub_caddyfile false true
http_site=$(sed -n '/^http:\/\/{\$SELF_STEAL_DOMAIN} {/,/^}/p' "$CF")
assert_contains "$http_site" "handle /.well-known/acme-challenge/* {"
assert_contains "$http_site" "	handle {
		redir https://{\$SELF_STEAL_DOMAIN}{uri} permanent
	}"
assert_not_contains "$http_site" "401"
write_api_stub_caddyfile false

it "api-stub Caddyfile serves no files"
assert_not_contains "$caddyfile" "file_server"

it "api-stub Caddyfile has the domain, internal-TLS port and :80 blocks"
assert_contains "$caddyfile" 'http://{$SELF_STEAL_DOMAIN} {'
assert_contains "$caddyfile" 'https://{$SELF_STEAL_DOMAIN} {'
assert_contains "$caddyfile" ':{$SELF_STEAL_PORT} {'
assert_contains "$caddyfile" ':80 {'

it "auto-TLS api-stub Caddyfile does not pin certificate files"
assert_not_contains "$caddyfile" "tls /etc/caddy/ssl/"

it "manual-SSL api-stub Caddyfile pins /etc/caddy/ssl certificate files"
write_api_stub_caddyfile true
assert_contains "$(cat "$CF")" "tls /etc/caddy/ssl/fullchain.crt /etc/caddy/ssl/private.key"

it "the production protocols step fills the api-stub placeholder (TCP-only default)"
cp "$CF" "$SANDBOX/stub.caddy"
ENABLE_H3=false apply_caddy_protocols
assert_contains "$(cat "$CF")" "		protocols h1 h2
"
assert_not_contains "$(cat "$CF")" "__CADDY_PROTOCOLS__"

it "the production protocols step honours --h3 for the api-stub Caddyfile"
cp "$SANDBOX/stub.caddy" "$CF"
ENABLE_H3=true apply_caddy_protocols
assert_contains "$(cat "$CF")" "protocols h1 h2 h3"
ENABLE_H3=false

# --- Caddy trojan fallback -----------------------------------------------------
it "TROJAN_FALLBACK=false appends nothing"
write_api_stub_caddyfile false
before=$(cat "$CF")
TROJAN_FALLBACK=false append_trojan_fallback_caddy
assert_eq "$(cat "$CF")" "$before"

it "api-stub trojan fallback is http://:PORT with the JSON 401 body"
TROJAN_FALLBACK=true TROJAN_FALLBACK_PORT=7077 append_trojan_fallback_caddy
assert_contains "$(cat "$CF")" "http://:7077 {"
tail_block=$(sed -n '/^http:\/\/:7077 {/,$p' "$CF")
assert_contains "$tail_block" 'respond `'"$BODY"'` 401'

it "api-stub trojan fallback is idempotent (whole file unchanged on a second call)"
cp "$CF" "$SANDBOX/once.caddy"
TROJAN_FALLBACK=true TROJAN_FALLBACK_PORT=7077 append_trojan_fallback_caddy
assert_files_identical "$CF" "$SANDBOX/once.caddy"

it "the Caddy fallback listener enables h2c explicitly, scoped to its own address"
assert_eq "$(count "$CF" 'servers 127.0.0.1:7077 {')" "1"
assert_contains "$(cat "$CF")" "		protocols h1 h2c"

it "the h2c option sits inside the single global block and leaves the other servers block alone"
assert_eq "$(awk '/^\{$/ { n++ } END { print n }' "$CF")" "1"
assert_contains "$(cat "$CF")" "protocols __CADDY_PROTOCOLS__
		listener_wrappers {"

it "the fallback never uses a loopback address or a bare port in the site label"
assert_eq "$(count "$CF" '^http://127')" "0"

it "template trojan fallback serves the site with file_server"
CONTENT_MODE=template
printf '{\n\tadmin off\n}\n' > "$CF"
TROJAN_FALLBACK=true TROJAN_FALLBACK_PORT=7100 append_trojan_fallback_caddy
tail_block=$(sed -n '/^http:\/\/:7100 {/,$p' "$CF")
assert_contains "$tail_block" "root * /var/www/html"
assert_contains "$tail_block" "try_files {path} /index.html"
assert_contains "$tail_block" "file_server"

it "template trojan fallback has no JSON 401"
assert_not_contains "$tail_block" "401"

it "the fallback works on top of a manual-SSL Caddyfile too"
CONTENT_MODE=api-stub
write_api_stub_caddyfile true
TROJAN_FALLBACK=true TROJAN_FALLBACK_PORT=7077 append_trojan_fallback_caddy
assert_eq "$(count "$CF" '^http://:7077 {')" "1"

it "no Caddyfile means no fallback and no error"
rm -f "$CF"
TROJAN_FALLBACK=true append_trojan_fallback_caddy
assert_rc "$?" 0

# --- nginx trojan fallback -----------------------------------------------------
NF="$APP_DIR/conf.d/trojan-fallback.conf"

it "TROJAN_FALLBACK=false writes no nginx fallback"
TROJAN_FALLBACK=false write_trojan_fallback_nginx
assert_file_missing "$NF"

it "nginx fallback listens on loopback with server_name _"
CONTENT_MODE=template TROJAN_FALLBACK=true TROJAN_FALLBACK_PORT=7077 write_trojan_fallback_nginx
assert_contains "$(cat "$NF")" "listen 127.0.0.1:7077;"
assert_contains "$(cat "$NF")" "server_name _;"

it "nginx fallback enables http2 so h2c prior-knowledge clients are served"
assert_contains "$(cat "$NF")" "http2 on;"

it "template nginx fallback serves the web root"
assert_contains "$(cat "$NF")" "root /var/www/html;"

it "api-stub nginx fallback also enables http2 (h2c)"
CONTENT_MODE=api-stub TROJAN_FALLBACK=true TROJAN_FALLBACK_PORT=7077 write_trojan_fallback_nginx
assert_contains "$(cat "$NF")" "http2 on;"

it "api-stub nginx fallback returns the JSON 401"
CONTENT_MODE=api-stub TROJAN_FALLBACK=true write_trojan_fallback_nginx
assert_contains "$(cat "$NF")" "default_type application/json;"
assert_contains "$(cat "$NF")" "return 401 '$BODY';"

it "nginx fallback honours a custom port"
CONTENT_MODE=api-stub TROJAN_FALLBACK=true TROJAN_FALLBACK_PORT=8123 write_trojan_fallback_nginx
assert_contains "$(cat "$NF")" "listen 127.0.0.1:8123;"

# --- nginx api-stub site config (rendered from create_nginx_config) ------------
# create_nginx_config is too big to run here, so run the two api-stub heredoc
# branches (socket, TCP) exactly as written in the script and check the output.
nginx_src=$(awk '/^create_nginx_config\(\) \{/ { f = 1 } f { print } /^# ===== TESTABLE-BLOCK: acme-install-flow/ { f = 0 }' "$SCRIPT_UNDER_TEST")
render_stub_branch() {   # $1 = 1 (socket) or 2 (TCP)
    local out="$SANDBOX/nginx-stub-$1"
    mkdir -p "$out/conf.d"
    printf '%s\n' "$nginx_src" | awk -v n="$1" '
        /if \[ "\$CONTENT_MODE" = "api-stub" \]; then/ { c++; inside = (c == n); next }
        inside && /^        else$/ { inside = 0 }
        inside { print }' > "$out/branch.sh"
    ( APP_DIR="$out" domain=example.com port=9443 SOCKET_PATH=/dev/shm/nginx.sock
      # shellcheck disable=SC1090
      . "$out/branch.sh" ) || return 1
    cat "$out/conf.d/selfsteal.conf"
}
sock_conf=$(render_stub_branch 1)
tcp_conf=$(render_stub_branch 2)
# the production cipher line, rendered from the website-template branch
upstream_cipher=$(printf '%s\n' "$nginx_src" | grep -m1 '^    ssl_ciphers ')

it "rendered nginx api-stub configs exist for both socket and TCP modes"
assert_contains "$sock_conf" "server_name example.com;"
assert_contains "$tcp_conf" "server_name example.com;"

it "rendered nginx api-stub configs return the JSON 401 on HTTPS and keep the ACME location"
for conf in "$sock_conf" "$tcp_conf"; do
    assert_contains "$conf" "return 401 '$BODY';"
    assert_contains "$conf" "default_type application/json;"
    assert_contains "$conf" "location ^~ /.well-known/acme-challenge/"
done

it "rendered nginx api-stub configs redirect port 80 to HTTPS and never answer 401 there"
for conf in "$sock_conf" "$tcp_conf"; do
    http80=$(printf '%s\n' "$conf" | awk '/^server \{/ { n++ } n == 1 { print }')
    assert_contains "$http80" "listen 80 default_server;"
    assert_contains "$http80" 'return 301 https://$host$request_uri;'
    assert_not_contains "$http80" "401"
    assert_not_contains "$http80" "return 204"
done

it "rendered nginx api-stub configs keep the upstream listen lines"
assert_contains "$sock_conf" "listen unix:/dev/shm/nginx.sock ssl proxy_protocol http2;"
assert_contains "$tcp_conf" "listen 127.0.0.1:9443 ssl proxy_protocol http2;"

it "rendered nginx api-stub configs keep the upstream cipher line"
for conf in "$sock_conf" "$tcp_conf"; do
    assert_eq "$(printf '%s\n' "$conf" | grep -c -F -x -- "$upstream_cipher")" "1"
done

it "rendered nginx api-stub configs serve no static files"
assert_not_contains "$sock_conf$tcp_conf" "/index.html"

it "create_nginx_config writes the trojan fallback last"
assert_contains "$(printf '%s\n' "$nginx_src" | tail -5)" "write_trojan_fallback_nginx"

# --- install settings persisted in .env and reused on reinstall -----------------
reset_settings() {
    CONTENT_MODE=template TROJAN_FALLBACK=false TROJAN_FALLBACK_PORT=7077
    EXTERNAL_CERT=false ACME_SERVER=letsencrypt REMNANODE_CONTAINER=remnanode
    CONTENT_MODE_EXPLICIT=false TROJAN_FALLBACK_EXPLICIT=false EXTERNAL_CERT_EXPLICIT=false
    ACME_SERVER_EXPLICIT=false REMNANODE_CONTAINER_EXPLICIT=false
}
OLD_ENV="$SANDBOX/old.env"
printf 'SELF_STEAL_DOMAIN=example.com\nSELF_STEAL_PORT=9443\n' > "$OLD_ENV"
reset_settings
CONTENT_MODE=api-stub TROJAN_FALLBACK=true TROJAN_FALLBACK_PORT=7100 EXTERNAL_CERT=true ACME_SERVER=letsencrypt_test REMNANODE_CONTAINER=node1
append_install_settings_env "$OLD_ENV"

it "install settings are stored as comments, so they never reach the container environment"
assert_contains "$(cat "$OLD_ENV")" "# CONTENT_MODE=api-stub"
assert_eq "$(grep -v '^#' "$OLD_ENV" | grep -c TROJAN || true)" "0"

it "a reinstall defaults to the previous install's settings (staging CA is not carried over, F7)"
reset_settings
apply_previous_install_settings "$OLD_ENV"
assert_eq "$CONTENT_MODE/$TROJAN_FALLBACK/$TROJAN_FALLBACK_PORT/$EXTERNAL_CERT/$ACME_SERVER/$REMNANODE_CONTAINER" "api-stub/true/7100/true/letsencrypt/node1"

it "flags win over the previous install's settings"
reset_settings
CONTENT_MODE_EXPLICIT=true TROJAN_FALLBACK_EXPLICIT=true EXTERNAL_CERT_EXPLICIT=true ACME_SERVER_EXPLICIT=true REMNANODE_CONTAINER_EXPLICIT=true
apply_previous_install_settings "$OLD_ENV"
assert_eq "$CONTENT_MODE/$TROJAN_FALLBACK/$TROJAN_FALLBACK_PORT/$EXTERNAL_CERT/$ACME_SERVER/$REMNANODE_CONTAINER" "template/false/7077/false/letsencrypt/remnanode"

it "the summary reports what is kept and what changed"
reset_settings
CONTENT_MODE=template CONTENT_MODE_EXPLICIT=true
apply_previous_install_settings "$OLD_ENV"
changes=$(describe_install_settings_changes)
assert_contains "$changes" "Content Mode: api-stub -> template (changed)"
assert_contains "$changes" "Trojan Fallback Port: 7100 (kept from previous install)"

it "no previous install means no defaults and no change lines"
reset_settings
apply_previous_install_settings "$SANDBOX/missing.env"
assert_eq "$CONTENT_MODE/$TROJAN_FALLBACK/$EXTERNAL_CERT" "template/false/false"
assert_eq "$(describe_install_settings_changes)" ""

it "tampered values in the old .env are ignored"
printf '# CONTENT_MODE=evil\n# TROJAN_FALLBACK_PORT=99999\n# REMNANODE_CONTAINER=a;b\n# ACME_SERVER=x y\n' > "$SANDBOX/bad.env"
reset_settings
apply_previous_install_settings "$SANDBOX/bad.env"
assert_eq "$CONTENT_MODE/$TROJAN_FALLBACK_PORT/$REMNANODE_CONTAINER/$ACME_SERVER" "template/7077/remnanode/letsencrypt"

it "both config writers persist the settings and install_command reads them before removal"
assert_contains "$(awk '/^create_caddy_config\(\) \{/ { f = 1 } f { print } /^# Create Nginx configuration files/ { f = 0 }' "$SCRIPT_UNDER_TEST")" 'append_install_settings_env "$APP_DIR/.env"'
assert_contains "$(awk '/^create_nginx_config\(\) \{/ { f = 1 } f { print } /^# ===== TESTABLE-BLOCK: acme-install-flow/ { f = 0 }' "$SCRIPT_UNDER_TEST")" 'append_install_settings_env "$APP_DIR/.env"'
assert_contains "$(awk '/^install_command\(\) \{/ { f = 1 } f { print } f && $0 == "}" { f = 0 }' "$SCRIPT_UNDER_TEST")" 'apply_previous_install_settings "$prev_env"'

# --- install_command wiring ----------------------------------------------------
install_src=$(awk '/^install_command\(\) \{/ { f = 1 } f { print } f && $0 == "}" { f = 0 }' "$SCRIPT_UNDER_TEST")
prompt_cond=$(printf '%s\n' "$install_src" | grep -m1 'CONTENT_MODE" != "api-stub" \] && stdin_is_terminal')
prompt_cond="${prompt_cond#    if }"; prompt_cond="${prompt_cond%; then}"

stdin_is_terminal() { return "${FAKE_TTY_RC:-1}"; }
prompt_fires() { eval "$prompt_cond"; }

it "the content prompt condition was found"
assert_contains "$prompt_cond" "stdin_is_terminal"

it "the content prompt fires on a TTY with no flags"
FORCE_MODE=false FORCE_TEMPLATE="" CONTENT_MODE=template FAKE_TTY_RC=0
prompt_fires; assert_rc "$?" 0

it "the content prompt never fires without a TTY"
FORCE_MODE=false FORCE_TEMPLATE="" CONTENT_MODE=template FAKE_TTY_RC=1
prompt_fires; assert_rc "$?" 1

it "the content prompt never fires with --force"
FORCE_MODE=true FORCE_TEMPLATE="" CONTENT_MODE=template FAKE_TTY_RC=0
prompt_fires; assert_rc "$?" 1

it "the content prompt never fires with --template"
FORCE_MODE=false FORCE_TEMPLATE=5 CONTENT_MODE=template FAKE_TTY_RC=0
prompt_fires; assert_rc "$?" 1

it "the content prompt never fires with --api-stub"
FORCE_MODE=false FORCE_TEMPLATE="" CONTENT_MODE=api-stub FAKE_TTY_RC=0
prompt_fires; assert_rc "$?" 1

it "a Caddy install prints one warning about the Go net/http2 fingerprint and points at --nginx"
assert_eq "$(printf '%s\n' "$install_src" | grep -c 'Caddy.s HTTP/2 looks like Go net/http2')" "1"
assert_contains "$install_src" 'use --nginx to avoid it'

it "--h3 with Nginx warns that it is Caddy-only and ignored"
assert_contains "$install_src" '"--h3 applies to Caddy only, ignored for Nginx"'
assert_contains "$install_src" 'WEB_SERVER" = "nginx" ] && [ "${ENABLE_H3:-false}" = true ]'

it "the template download is skipped in api-stub mode"
assert_contains "$install_src" 'installed_template="API stub (401)"'

it "install_command runs the trojan fallback port guard"
assert_contains "$install_src" 'check_trojan_fallback_port "$port" || return 1'

check_port() { TROJAN_FALLBACK_PORT="$1" check_trojan_fallback_port "${2:-9443}" 2>/dev/null; }

it "the port guard accepts an ordinary port"
check_port 7077; assert_rc "$?" 0

it "the port guard rejects 80, 443 and the HTTPS port"
check_port 80; r1=$?; check_port 443; r2=$?; check_port 9443; r3=$?
assert_eq "$r1$r2$r3" "111"

it "the port guard compares numerically against a zero-padded HTTPS port"
check_port 9443 09443; assert_rc "$?" 1

it "the port guard rejects leading zeros, zero, out-of-range and non-numeric ports"
check_port 07077; r1=$?; check_port 0; r2=$?; check_port 65536; r3=$?; check_port abc; r4=$?; check_port ""; r5=$?
assert_eq "$r1$r2$r3$r4$r5" "11111"

it "the port guard survives a huge number without an arithmetic error"
check_port 99999999999999999999999; assert_rc "$?" 1

it "template_command refuses an api-stub installation"
assert_contains "$(awk '/^template_command\(\) \{/ { f = 1 } f { print } f && $0 == "}" { f = 0 }' "$SCRIPT_UNDER_TEST")" "missing or invalid credentials"

# --- template download through the GitHub API ------------------------------------
eval "$(awk '/^download_via_api\(\) \{/ { f = 1 } f { print } f && $0 == "}" { f = 0 }' "$SCRIPT_UNDER_TEST")"
show_download_summary() { :; }
# The tree as api.github.com returns it (pretty-printed, "key": "value"), or compact
tree_json() {
    local e sep="" nl=$'\n'
    [ "$1" = compact ] && nl=""
    printf '{%s"tree": [' "$nl"
    for e in sni-templates/converter:tree sni-templates/converter/index.html:blob \
        sni-templates/converter/assets:tree sni-templates/converter/assets/v1/style.css:blob \
        sni-templates/converter-x/index.html:blob selfsteal.sh:blob; do
        if [ "$1" = compact ]; then
            printf '%s{"path":"%s","mode":"100644","type":"%s","sha":"0"}' "$sep" "${e%:*}" "${e##*:}"
        else
            printf '%s\n    {\n      "path": "%s",\n      "mode": "100644",\n      "type": "%s",\n      "sha": "0"\n    }' "$sep" "${e%:*}" "${e##*:}"
        fi
        sep=","
    done
    printf '%s]}%s' "$nl" "$nl"
}
# run_api <pretty|compact>: prints the downloaded files; every request goes to the curl stub
run_api() {
    local dir="$SANDBOX/api-$1" fmt="$1"
    mkdir -p "$dir"
    (
        cd "$dir" || exit 1
        wget() { return 1; }
        curl() {
            local url="" out=""
            while [ $# -gt 0 ]; do
                case "$1" in -o) out="$2"; shift ;; http*) url="$1" ;; esac
                shift
            done
            case "$url" in
                https://api.github.com/*) tree_json "$fmt" ;;
                */sni-templates/converter/assets) return 22 ;;
                *) printf '%s' "$url" > "$out" ;;
            esac
        }
        download_via_api converter >/dev/null 2>&1 || echo "rc=$?"
        find . -type f | sort
    )
}

it "the GitHub API download gets every file of the template, nested ones included"
assert_eq "$(run_api pretty)" "./assets/v1/style.css
./index.html"

it "...from this repository's raw URL"
assert_eq "$(cat "$SANDBOX/api-pretty/assets/v1/style.css")" "https://raw.githubusercontent.com/celestialhq/obla-node-starter/main/sni-templates/converter/assets/v1/style.css"

it "...and also when the API answers with compact JSON"
assert_eq "$(run_api compact)" "./assets/v1/style.css
./index.html"

# --- argument parsing ----------------------------------------------------------
it "--trojan-fallback-port rejects a non-numeric port"
out=$(bash "$SCRIPT_UNDER_TEST" --trojan-fallback-port=abc help 2>&1); rc=$?
assert_rc "$rc" 1

it "--trojan-fallback-port rejects leading zeros, out-of-range, huge and missing values"
rc_all=""
for v in 07077 65536 99999999999999999999999 0; do
    bash "$SCRIPT_UNDER_TEST" --trojan-fallback-port="$v" help >/dev/null 2>&1; rc_all="$rc_all$?"
done
bash "$SCRIPT_UNDER_TEST" --trojan-fallback-port >/dev/null 2>&1; rc_all="$rc_all$?"
assert_eq "$rc_all" "11111"

it "--api-stub and --trojan-fallback are accepted flags"
out=$(bash "$SCRIPT_UNDER_TEST" --api-stub --trojan-fallback-port 7100 help 2>&1)
assert_not_contains "$out" "Unknown option"

it "help documents the new flags"
assert_contains "$out" "--api-stub"
assert_contains "$out" "--trojan-fallback-port"

finish_suite
