# tests

Plain-shell test suites (no bats required).

```bash
bash tests/run-in-docker.sh               # everything, in a Debian container (use this on Windows/macOS)
bash tests/run-tests.sh                   # everything, on a Linux host
bash tests/test-selfsteal-nginx.sh        # one suite
```

Git Bash on Windows gives false failures (file modes, CRLF, missing GNU tools); run the suites in
Linux, which `run-in-docker.sh` does for you.

## How they load the code under test

Production code is read straight out of the scripts; nothing is copied. Two ways:

- `load_function_from FILE NAME` (defined per suite): copies one function from `NAME() {` up to
  the first `}` in column 0.
- `load_blocks <name>...` in `lib/harness.sh`: for code whose heredocs contain a bare `}` in
  column 0 (Caddyfile / nginx templates), the script marks the region

  ```bash
  # ===== TESTABLE-BLOCK: <name> =====
  ...
  # ===== END TESTABLE-BLOCK: <name> =====
  ```

  and the harness extracts and sources it from `$SCRIPT_UNDER_TEST` (set it before sourcing the
  harness; default `remnanode.sh`).

## Suites

| Suite | Covers |
|---|---|
| `test-remnanode-version.sh` | old package-based and new bundled node versions, menu/status output with built-in or external Xray, and missing metadata (needs Node.js; skips without it) |
| `test-remnanode-safety.sh` | bounded, non-fatal IP lookup; checksum-verified, test-run Xray swap with `xray.bak` rollback; set -e-safe volume counting; pull retry status; running-only status; per-command `--help`/`-n`; `.env` permissions; node-service-only compose edits; s6 / supervisord Xray logs; roscomvpn geodata (generated updater script, idempotent mounts on the node service only, mounts kept by `core-update` and restore-to-default, `roscomvpn` dispatch); `enable-cert-volume` (auto-detect or `--cert-dir`, one mount at `/etc/ssl/selfsteal`, validation and rollback, `--cert-dir` rejected elsewhere) |
| `test-selfsteal-server-choice.sh` | the installer's Nginx/Caddy question (Nginx is the default): Enter/1/2, retry on bad input, no prompt with `--caddy`/`--nginx`, `--force`, no TTY or an existing install, and an existing Caddy install staying on Caddy |
| `test-selfsteal-nginx.sh` | Nginx mode of `selfsteal.sh`: patched stable Alpine image for new installs, `update` reporting the running NGINX version and the nginx2root warning, no change to containers while reporting |
| `test-selfsteal-acme.sh` | certificates in `selfsteal.sh` (acme.sh over HTTP-01 through a webroot served on port 80): webroot helpers, temporary bootstrap certificate, port 80 preflight, issue/force-renew argv and failure handling during install, acme.sh cron job, reload commands, Caddyfile and nginx renders with the ACME route ahead of the redirect (port 80 never answers 204/401 in any render), external-cert plumbing shared with remnanode, forced renewal and `renew-ssl` (webroot rewrite after a Caddy/Nginx switch, cron job repair), domain validation, SSL option conflicts, uninstall, deprecated `--acme-port` |
| `test-selfsteal-content.sh` | `--api-stub` (JSON 401 on HTTPS, port 80 redirects, in the Caddyfile and nginx site), the Caddy Go-HTTP/2 and `--h3`-with-Nginx warnings, trojan plain-HTTP fallback for Caddy and Nginx, install settings remembered in `.env` and reused on reinstall, template download through the GitHub API, `install_command` wiring and argument parsing of these flags |
| `test-warp.sh` | `warp.sh` (warp-manager): temporary DNS restored on early failure / signal / success, `Table = off` + rp_filter in the wg-quick profile, service restart on reinstall, `Account type` parsing, `degraded` WARP state, license-key escaping and rollback, confirmed `remove-warp`, legacy `wtm` cleanup, no Tor left (grep gates, `install-tor` unknown, help without Tor) |

`docker` and `curl` are stubbed through a `PATH` shim per sandbox (see `lib/harness.sh`); no suite
starts or modifies real containers.

## Manual checks

`manual/validate-http01-containers.sh` is not part of `run-tests.sh` (the runner only picks up
`test-*.sh`). It renders the external-cert Caddy and Nginx configs with the real functions of
`selfsteal.sh`, starts them in real containers and checks that `/.well-known/acme-challenge/<token>`
is served from the webroot on port 80, an unknown token gives 404, port 80 redirects to HTTPS with 301 for
both the template site and the API stub (the stub's JSON 401 is HTTPS-only), the config loads (`nginx -t` / `caddy adapt`) and the HTTPS site
answers with the temporary bootstrap certificate. It needs Docker and pulls `caddy:2.11.4`,
`nginx:1.30.7-alpine`, `curlimages/curl` and `debian:stable-slim`:

```bash
bash tests/manual/validate-http01-containers.sh
```
