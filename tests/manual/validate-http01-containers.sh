#!/usr/bin/env bash
# MANUAL check (not part of run-tests.sh): renders the external-cert Caddy and Nginx
# configs of selfsteal.sh, starts them in real containers and verifies that
#   - /.well-known/acme-challenge/<token> is served from the webroot on port 80
#   - an unknown challenge file is 404 and everything else keeps its behaviour
#     (301 redirect to HTTPS on port 80 for both the template site and the API stub;
#     the API stub answers its JSON 401 on HTTPS only)
#   - the web server really loads the config (nginx -t / caddy adapt) and the main
#     HTTPS site answers with the temporary bootstrap certificate (SNI via --resolve)
# Needs docker and the images caddy:2.11.4, nginx:1.30.7-alpine, curlimages/curl,
# debian:stable-slim (renders need openssl). Usage:  bash tests/manual/validate-http01-containers.sh
set -u

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CADDY_IMG=caddy:2.11.4
NGINX_IMG=nginx:1.30.7-alpine
CURL_IMG=curlimages/curl:latest
DOMAIN=example.com
HTTPS_PORT=9443
HOST_PORT=18080
SOCKET_PATH=/dev/shm/nginx.sock

case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) export MSYS_NO_PATHCONV=1; hostpath() { cygpath -m "$1"; } ;;
    *) hostpath() { printf '%s\n' "$1"; } ;;
esac

# ---------------------------------------------------------------------------------
# Phase 1 (inside a Debian container, has openssl): render the configs with the real
# functions of selfsteal.sh into /out/<setup>/
# ---------------------------------------------------------------------------------
if [ "${1:-}" = "--render" ]; then
    OUT=/out
    SCRIPT_UNDER_TEST=/w/selfsteal.sh
    . /w/tests/lib/harness.sh
    SCRIPT_UNDER_TEST=/w/selfsteal.sh
    function_src() { awk -v n="$1" '$0 == n "() {" { f = 1 } f { print } f && $0 == "}" { exit }' "$SCRIPT_UNDER_TEST"; }
    eval "$(awk '/^(ACME_BOOTSTRAP_ORG|TROJAN_FALLBACK|TROJAN_FALLBACK_PORT|EXTERNAL_CERT|REMNANODE_CONTAINER|SHARED_SSL_BASE|REMNANODE_CERT_MOUNT_TARGET|ACME_SERVER|API_STUB_BODY)=/ { print }' "$SCRIPT_UNDER_TEST")"
    CONTENT_MODE_EXPLICIT=false TROJAN_FALLBACK_EXPLICIT=false EXTERNAL_CERT_EXPLICIT=false
    ACME_SERVER_EXPLICIT=false REMNANODE_CONTAINER_EXPLICIT=false
    load_blocks install-settings acme-webroot acme-issue acme-install-flow ssl-dir caddy-api-stub trojan-fallback
    log_info() { :; }; log_success() { :; }; log_warning() { :; }; log_error() { :; }
    WHITE="" GRAY="" CYAN="" YELLOW="" RED="" GREEN="" BLUE="" NC=""
    create_dir_safe() { mkdir -p "$1"; }
    eval "$(awk '/^create_caddy_config\(\) \{/ { f = 1 } /^# Create Nginx configuration files/ { f = 0 } f { print }' "$SCRIPT_UNDER_TEST")"
    eval "$(awk '/^create_nginx_config\(\) \{/ { f = 1 } /^# ===== TESTABLE-BLOCK: acme-install-flow/ { f = 0 } f { print }' "$SCRIPT_UNDER_TEST")"
    NODE_IP=203.0.113.9 CADDY_VERSION=2.11.4 NGINX_VERSION=1.30.7-alpine VOLUME_PREFIX=caddy
    TROJAN_FALLBACK=false ENABLE_H3=false MANUAL_SSL_CERT="" MANUAL_SSL_KEY=""
    CONTAINER_NAME=selfsteal-http01 SOCKET_PATH=/dev/shm/nginx.sock
    DEBUG_MODE=false
    set +u

    render() {   # name web content mode
        APP_DIR="$OUT/$1"; HTML_DIR="$APP_DIR/html"; SHARED_SSL_BASE="$APP_DIR/shared"
        rm -rf "$APP_DIR"; mkdir -p "$APP_DIR"
        WEB_SERVER=$2 CONTENT_MODE=$3 EXTERNAL_CERT=true USE_SOCKET=false
        [ "$4" = socket ] && USE_SOCKET=true
        if [ "$2" = caddy ]; then create_caddy_config "$DOMAIN" "$HTTPS_PORT" >/dev/null
        else create_nginx_config "$DOMAIN" "$HTTPS_PORT" >/dev/null; fi || echo "render failed: $1" >&2
        echo "x" > "$HTML_DIR/index.html"
        chmod -R a+rX "$APP_DIR"
    }
    render caddy-template caddy template -
    render caddy-apistub  caddy api-stub  -
    render nginx-tcp-template   nginx template tcp
    render nginx-tcp-apistub    nginx api-stub tcp
    render nginx-sock-template  nginx template socket
    render nginx-sock-apistub   nginx api-stub socket
    exit 0
fi

# ---------------------------------------------------------------------------------
# Phase 2 (host): start the containers and probe them
# ---------------------------------------------------------------------------------
WORK="$(mktemp -d)"
CONTAINER=""
PASS=0 FAIL=0
cleanup() {
    [ -n "$CONTAINER" ] && docker rm -f "$CONTAINER" >/dev/null 2>&1
    rm -rf "${WORK:?}"
}
trap cleanup EXIT

ok()   { PASS=$((PASS + 1)); echo "  ok   $*"; }
bad()  { FAIL=$((FAIL + 1)); echo "  FAIL $*"; }
check() {   # description expected actual
    if [ "$2" = "$3" ]; then ok "$1 ($3)"; else bad "$1: expected $2, got $3"; fi
}
http_code() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H "Host: $DOMAIN" "http://127.0.0.1:$HOST_PORT$1" 2>/dev/null; }

echo "== render configs (debian + openssl) =="
mkdir -p "$WORK/out"
docker run --rm -v "$(hostpath "$REPO_ROOT"):/w:ro" -v "$(hostpath "$WORK/out"):/out" -w /w debian:stable-slim bash -c '
    apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq openssl >/dev/null 2>&1
    bash /w/tests/manual/validate-http01-containers.sh --render' || { echo "render phase failed"; exit 1; }

start_container() {   # name, args...; waits until port 80 answers
    local name="$1"; shift
    CONTAINER="selfsteal-http01-test"
    docker rm -f "$CONTAINER" >/dev/null 2>&1
    docker run -d --rm --name "$CONTAINER" -p "127.0.0.1:$HOST_PORT:80" "$@" >/dev/null || return 1
    local i
    for i in $(seq 1 30); do
        [ "$(http_code /nothing)" != 000 ] && return 0
        sleep 1
    done
    echo "  container logs:"; docker logs "$CONTAINER" 2>&1 | tail -15
    return 1
}
stop_container() { docker rm -f "$CONTAINER" >/dev/null 2>&1; CONTAINER=""; }

probe_http() {   # name, template|api-stub
    local name="$1" kind="$2" dir="$WORK/out/$1" token
    token="tok-$RANDOM$RANDOM"
    mkdir -p "$dir/html/.well-known/acme-challenge"
    echo "$token" > "$dir/html/.well-known/acme-challenge/x"
    chmod a+r "$dir/html/.well-known/acme-challenge/x"
    check "$name: challenge file is served" "200" "$(http_code /.well-known/acme-challenge/x)"
    check "$name: challenge body is the token" "$token" "$(curl -s --max-time 5 -H "Host: $DOMAIN" "http://127.0.0.1:$HOST_PORT/.well-known/acme-challenge/x")"
    check "$name: unknown challenge file" "404" "$(http_code /.well-known/acme-challenge/nope)"
    # port 80 redirects for both kinds ($kind only labels the check); the stub's 401 is HTTPS-only
    check "$name ($kind): other paths redirect to HTTPS" "301" "$(http_code /foo)"
    check "$name ($kind): the redirect target is https://$DOMAIN/foo" "https://$DOMAIN/foo" "$(curl -s --max-time 5 -o /dev/null -D - -H "Host: $DOMAIN" "http://127.0.0.1:$HOST_PORT/foo" | tr -d '\r' | sed -n 's/^[Ll]ocation: //p')"
    # HTTP/1.0 probes may send no Host header at all; the redirect must still name the domain
    check "$name ($kind): a request without Host redirects to the domain" "https://$DOMAIN/foo" "$(curl -s --http1.0 --max-time 5 -o /dev/null -D - -H 'Host:' "http://127.0.0.1:$HOST_PORT/foo" | tr -d '\r' | sed -n 's/^[Ll]ocation: //p')"
    # a file created after the server started must be visible at once (no caching)
    echo "late" > "$dir/html/.well-known/acme-challenge/late"; chmod a+r "$dir/html/.well-known/acme-challenge/late"
    check "$name: a file created later is served" "200" "$(http_code /.well-known/acme-challenge/late)"
}

https_check() {   # name [extra curl args]  (curl runs in the network namespace of the container)
    local name="$1" out; shift
    out=$(docker run --rm --network "container:$CONTAINER" "$CURL_IMG" -sk --max-time 8 "$@" -o /dev/null -w '%{http_code} %{ssl_verify_result}' \
        --resolve "$DOMAIN:$HTTPS_PORT:127.0.0.1" "https://$DOMAIN:$HTTPS_PORT/" 2>&1 || true)
    case "$out" in
        200\ *|401\ *) ok "$name: main site answers over HTTPS with the bootstrap certificate (SNI $DOMAIN) -> $out" ;;
        *) bad "$name: HTTPS main site: $out" ;;
    esac
    local subj
    subj=$(docker run --rm --network "container:$CONTAINER" "$CURL_IMG" -skv --max-time 8 "$@" -o /dev/null \
        --resolve "$DOMAIN:$HTTPS_PORT:127.0.0.1" "https://$DOMAIN:$HTTPS_PORT/" 2>&1 | grep -i 'subject:' | head -1 || true)
    case "$subj" in
        *selfsteal-bootstrap*) ok "$name: HTTPS serves the bootstrap certificate (${subj#* })" ;;
        *) bad "$name: served certificate is not the bootstrap one: $subj" ;;
    esac
}

run_caddy() {   # name, template|api-stub
    local name="$1" kind="$2" dir="$WORK/out/$1"
    echo "== Caddy $kind (external-cert) =="
    mkdir -p "$dir/logs"; chmod a+rwx "$dir/logs"
    local adapt
    adapt=$(docker run --rm -v "$(hostpath "$dir/Caddyfile"):/etc/caddy/Caddyfile:ro" -e "SELF_STEAL_DOMAIN=$DOMAIN" -e "SELF_STEAL_PORT=$HTTPS_PORT" "$CADDY_IMG" \
        caddy adapt --config /etc/caddy/Caddyfile 2>&1) && ok "$name: caddy adapt accepts the Caddyfile" || { bad "$name: caddy adapt failed: $adapt"; return; }
    local routes
    routes=$(printf '%s' "$adapt" | grep -o 'acme-challenge[^"]*\|"static_response"\|"redir\|"Location"' | head -3 | tr '\n' ' ')
    case "$routes" in
        acme-challenge*) ok "$name: adapted JSON lists the acme-challenge route before the redirect/stub ($routes)" ;;
        *) bad "$name: acme-challenge route is not first in the adapted JSON: $routes" ;;
    esac
    start_container "$name" \
        -v "$(hostpath "$dir/Caddyfile"):/etc/caddy/Caddyfile" \
        -v "$(hostpath "$dir/html"):/var/www/html" \
        -v "$(hostpath "$dir/logs"):/var/log/caddy" \
        -v "$(hostpath "$dir/shared/$DOMAIN"):/etc/caddy/ssl:ro" \
        -e "SELF_STEAL_DOMAIN=$DOMAIN" -e "SELF_STEAL_PORT=$HTTPS_PORT" \
        "$CADDY_IMG" || { bad "$name: container did not start"; stop_container; return; }
    probe_http "$name" "$kind"
    https_check "$name"
    stop_container
}

run_nginx() {   # name, template|api-stub, tcp|socket
    local name="$1" kind="$2" mode="$3" dir="$WORK/out/$1"
    echo "== Nginx $kind / $mode (external-cert) =="
    local common=(-v "$(hostpath "$dir/nginx.conf"):/etc/nginx/nginx.conf:ro" -v "$(hostpath "$dir/conf.d"):/etc/nginx/conf.d:ro"
        -v "$(hostpath "$dir/html"):/var/www/html:ro" -v "$(hostpath "$dir/ssl"):/etc/nginx/ssl:ro")
    local t
    t=$(docker run --rm "${common[@]}" "$NGINX_IMG" nginx -t 2>&1) && ok "$name: nginx -t" || { bad "$name: nginx -t: $t"; return; }
    start_container "$name" "${common[@]}" "$NGINX_IMG" || { bad "$name: container did not start"; stop_container; return; }
    probe_http "$name" "$kind"
    if [ "$mode" = tcp ]; then https_check "$name" --haproxy-protocol; fi
    stop_container
}

run_caddy caddy-template template
run_caddy caddy-apistub  api-stub
run_nginx nginx-tcp-template  template tcp
run_nginx nginx-tcp-apistub   api-stub tcp
run_nginx nginx-sock-template template socket
run_nginx nginx-sock-apistub  api-stub socket

echo
echo "validate-http01-containers: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
