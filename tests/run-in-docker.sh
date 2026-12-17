#!/usr/bin/env bash
# Runs the test suites inside a throwaway Debian container.
# Usage (from the repo root, any OS with Docker):
#   bash tests/run-in-docker.sh                         # all suites
#   bash tests/run-in-docker.sh test-selfsteal-nginx.sh # only the named suite(s)
set -euo pipefail
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) repo_root="$(cygpath -m "$repo_root")"; export MSYS_NO_PATHCONV=1 ;;
esac
exec docker run --rm -v "$repo_root:/w" -w /w/tests debian:stable-slim bash -c '
    apt-get update -qq >/dev/null 2>&1
    apt-get install -y -qq zip unzip curl nodejs ca-certificates jq openssl >/dev/null 2>&1
    if [ "$#" -eq 0 ]; then exec bash run-tests.sh; fi
    rc=0
    for suite in "$@"; do bash "$suite" || rc=1; echo; done
    exit "$rc"' run-in-docker "$@"
