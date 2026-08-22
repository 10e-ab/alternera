#!/bin/bash
#
# Run a protocol-conformance suite against a live ReactiveProxy.
#
# Usage:
#   ./conformance/run_conformance.sh <suite> [--sections "http2/6.5 hpack"]
#
# Suites:
#   h2spec   HTTP/2 (RFC 7540) + HPACK (RFC 7541) — needs the TLS reverse
#            listener (REVERSE_PROXY_ENABLED=true) and h2spec or docker.
#
# Environment (same contract as system_test/run_system_test.sh; the
# Observatory TestWorker sets these from the run's target):
#   PROXY_HOST / PROXY_PORT          proxy (default 127.0.0.1:8888)
#   PHOENIX_HOST / PHOENIX_PORT      dashboard (default 127.0.0.1:4000)
#   API_BASE_URL                     overrides the dashboard URL
#   TEST_API_KEY                     system-test API key (else .system_test_api_key)
#   TEST_TENANT_ID                   tenant the fixtures are created in
#   CONFORMANCE_REVERSE_TLS_PORT     reverse TLS listener (default 8443)
#   H2SPEC / H2SPEC_SECTIONS         see conformance/suites/h2spec.exs
#
# Output: streams the suite's progress, writes
# conformance/reports/conformance_<suite>_<ts>.{json,xml,log}, and ends with
# the `LOAD_TEST_EXIT_CODE:<n>` sentinel the Observatory worker watches for.
# Exit 0 = the suite executed (case failures live in the report), 2 = it
# could not run.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPORTS_DIR="$SCRIPT_DIR/reports"
mkdir -p "$REPORTS_DIR"

PROXY_HOST="${PROXY_HOST:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-8888}"
PHOENIX_HOST="${PHOENIX_HOST:-127.0.0.1}"
PHOENIX_PORT="${PHOENIX_PORT:-4000}"
REVERSE_TLS_PORT="${CONFORMANCE_REVERSE_TLS_PORT:-8443}"

SUITE=""
SECTIONS="${H2SPEC_SECTIONS:-}"

finish() {
  echo "LOAD_TEST_EXIT_CODE:$1"
  exit "$1"
}

while [[ $# -gt 0 ]]; do
  case $1 in
    --sections)
      SECTIONS="$2"
      shift 2
      ;;
    --help)
      sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*)
      echo "Unknown option: $1"
      finish 2
      ;;
    *)
      SUITE="$1"
      shift
      ;;
  esac
done

if [ -z "$SUITE" ]; then
  echo "ERROR: no suite given (try: h2spec)"
  finish 2
fi

SUITE_SCRIPT="$SCRIPT_DIR/suites/${SUITE}.exs"
if [ ! -f "$SUITE_SCRIPT" ]; then
  echo "ERROR: unknown suite '$SUITE' (no $SUITE_SCRIPT)"
  finish 2
fi

cd "$PROJECT_DIR" || finish 2

check_port() {
  local host=$1 port=$2
  if command -v nc &>/dev/null; then
    nc -z -w 3 "$host" "$port" 2>/dev/null
  else
    timeout 3 bash -c "echo > /dev/tcp/$1/$2" 2>/dev/null
  fi
}

echo "Conformance suite: $SUITE"
echo "Proxy: ${PROXY_HOST}:${PROXY_PORT}  Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}  Reverse TLS: 127.0.0.1:${REVERSE_TLS_PORT}"

if ! check_port "$PROXY_HOST" "$PROXY_PORT"; then
  echo "ERROR: proxy not reachable on ${PROXY_HOST}:${PROXY_PORT}"
  finish 2
fi

if ! check_port "$PHOENIX_HOST" "$PHOENIX_PORT"; then
  echo "ERROR: dashboard not reachable on ${PHOENIX_HOST}:${PHOENIX_PORT} (the suite creates its fixtures through the JSON:API)"
  finish 2
fi

# --no-deps-check: the release runner bundle (027) is pre-built and has no
# git binary — the lock check would shell out to git for git-sourced deps.
MIX_ENV="${MIX_ENV:-dev}" \
CONFORMANCE_REPORTS_DIR="$REPORTS_DIR" \
CONFORMANCE_REVERSE_TLS_PORT="$REVERSE_TLS_PORT" \
H2SPEC_SECTIONS="$SECTIONS" \
  mix run --no-deps-check --no-start "$SUITE_SCRIPT"
CODE=$?

finish "$CODE"
