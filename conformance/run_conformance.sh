#!/bin/bash
#
# Run a protocol-conformance suite against a live ReactiveProxy.
#
# Usage:
#   ./conformance/run_conformance.sh <suite> [--cases "1.* 6.*"] [--exclude-cases "9.*"]
#
# Suites:
#   h2spec            HTTP/2 (RFC 7540) + HPACK (RFC 7541) — needs the TLS
#                     reverse listener (REVERSE_PROXY_ENABLED=true) and h2spec
#                     or docker. Case patterns are spec sections ("http2/6.5").
#   autobahn-server   WebSocket (RFC 6455 + RFC 7692), our SERVER role — needs
#                     the PLAIN reverse listener and docker. Case patterns are
#                     Autobahn case ids ("6.*", "9.1.1").
#   autobahn-client   The same suite against our upstream CLIENT role. Also
#                     publishes a fuzzer port on loopback (default 9001).
#   testssl-ingress   TLS configuration of the PROXY PORT (secure ingress).
#                     Needs testssl.sh or docker. Creates no fixtures and needs
#                     NO dashboard. Case patterns are testssl SECTION names
#                     ("protocols vulnerabilities").
#   testssl-reverse   The same scan against the reverse TLS listener, with a
#                     site whose certificate is signed by a CA minted for the
#                     run (so the chain-of-trust check is a real one).
#   http11probe-reverse   NORMATIVE HTTP/1.1: 213 raw payloads scored against what
#                     RFC 9110/9112 REQUIRE — compliance, request smuggling,
#                     malformed input, normalization — through the PLAIN reverse
#                     listener. Needs docker AND a one-time
#                     ./conformance/http11probe_prepare.sh. Case patterns are ONE
#                     category ("Smuggling") or exact test ids
#                     ("SMUG-CHUNK-NEGATIVE").
#   http11probe-forward   The same normative corpus through the FORWARD proxy
#                     port, each case annotated with what the reverse listener
#                     did. Needs the prepare script above PLUS, on the proxy
#                     host: `127.0.0.5 probe` in /etc/hosts, `probe` on the SSRF
#                     allowlist, and HTTP11PROBE_SOURCE_IP (default 127.0.0.3)
#                     bound to a proxy user in TEST_TENANT_ID. The preflight
#                     names whichever is missing.
#   http-garden-reverse   Differential HTTP/1.1: the same payloads through the
#                     PLAIN reverse listener and through reference proxies
#                     (haproxy, nginx, pound), comparing what each EMITTED.
#                     Needs docker AND a one-time
#                     ./conformance/http_garden_prepare.sh. Case patterns are
#                     groups, ids or globs ("trophy", "ours/*chunk*").
#   http-garden-forward   The same corpus through the FORWARD proxy port
#                     (PROXY_HOST:PROXY_PORT), each case annotated with what
#                     the reverse listener did. Needs the garden prerequisites
#                     above PLUS, on the proxy host: `127.0.0.1 a` in
#                     /etc/hosts, `a` on the SSRF allowlist, port 80 free, and
#                     HTTP_GARDEN_SOURCE_IP (default 127.0.0.3) bound to a
#                     proxy user in TEST_TENANT_ID. The preflight names
#                     whichever is missing.
#
# --sections is kept as an alias for --cases (h2spec's word for the same thing).
#
# Environment (same contract as system_test/run_system_test.sh; the
# Observatory TestWorker sets these from the run's target):
#   PROXY_HOST / PROXY_PORT          proxy (default 127.0.0.1:8888)
#   PHOENIX_HOST / PHOENIX_PORT      dashboard (default 127.0.0.1:4000)
#   API_BASE_URL                     overrides the dashboard URL
#   TEST_API_KEY                     system-test API key (else .system_test_api_key)
#   TEST_TENANT_ID                   tenant the fixtures are created in
#   CONFORMANCE_REVERSE_TLS_PORT     reverse TLS listener (default 8443, h2spec)
#   CONFORMANCE_REVERSE_HTTP_PORT    plain reverse listener (default 8080, autobahn)
#   CONFORMANCE_CASES                case patterns, same as --cases
#   CONFORMANCE_EXCLUDE_CASES        case patterns to skip, same as --exclude-cases
#   H2SPEC / H2SPEC_SECTIONS         see conformance/suites/h2spec.exs
#   AUTOBAHN_IMAGE / AUTOBAHN_TIMEOUT_MS / CONFORMANCE_FUZZINGSERVER_PORT
#                                    see conformance/suites/autobahn-server.exs
#   TESTSSL / TESTSSL_IMAGE / TESTSSL_TIMEOUT_MS
#                                    see conformance/suites/testssl-ingress.exs
#   HTTP_GARDEN_DIR / HTTP_GARDEN_REFS / HTTP_GARDEN_ECHO_PORT /
#   HTTP_GARDEN_IMAGE / HTTP_GARDEN_TIMEOUT_MS / HTTP_GARDEN_SKIP_QUIRKS
#                                    see conformance/suites/http-garden-reverse.exs
#   HTTP_GARDEN_RELAY_PORT / HTTP_GARDEN_RELAY_BIND / HTTP_GARDEN_SOURCE_IP
#                                    see conformance/suites/http-garden-forward.exs
#   HTTP11PROBE_IMAGE / HTTP11PROBE_GRID / HTTP11PROBE_CASE_TIMEOUT_S /
#   HTTP11PROBE_TIMEOUT_MS           see conformance/suites/http11probe-reverse.exs
#   HTTP11PROBE_PORT / HTTP11PROBE_RELAY_BIND / HTTP11PROBE_SOURCE_IP /
#   HTTP11PROBE_ORIGIN_IP            see conformance/suites/http11probe-forward.exs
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
REVERSE_HTTP_PORT="${CONFORMANCE_REVERSE_HTTP_PORT:-8080}"

SUITE=""
# H2SPEC_SECTIONS is the pre-existing spelling; CONFORMANCE_CASES is the
# suite-neutral one the worker now sets. Either may arrive from the env.
CASES="${CONFORMANCE_CASES:-${H2SPEC_SECTIONS:-}}"
EXCLUDE_CASES="${CONFORMANCE_EXCLUDE_CASES:-}"

finish() {
  echo "LOAD_TEST_EXIT_CODE:$1"
  exit "$1"
}

while [[ $# -gt 0 ]]; do
  case $1 in
    --cases|--sections)
      CASES="$2"
      shift 2
      ;;
    --exclude-cases)
      EXCLUDE_CASES="$2"
      shift 2
      ;;
    --help)
      sed -n '2,60p' "$0" | sed 's/^# \{0,1\}//'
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
  echo "ERROR: no suite given (try: h2spec, autobahn-server, autobahn-client, testssl-ingress, testssl-reverse, http11probe-reverse, http11probe-forward, http-garden-reverse, http-garden-forward)"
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

# What each suite actually needs to be reachable before it starts. The
# testssl suites are the reason this is per-suite rather than a fixed pair:
# testssl-ingress scans the proxy port itself and creates no fixtures, so
# requiring a dashboard would refuse a run that would have worked.
NEED_PROXY=1
NEED_DASHBOARD=1

echo "Conformance suite: $SUITE"
case "$SUITE" in
  autobahn-*)
    echo "Proxy: ${PROXY_HOST}:${PROXY_PORT}  Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}  Reverse HTTP: 127.0.0.1:${REVERSE_HTTP_PORT}"
    ;;
  http-garden-reverse)
    NEED_PROXY=0
    echo "Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}  Reverse HTTP: 127.0.0.1:${REVERSE_HTTP_PORT}"
    ;;
  http-garden-forward)
    echo "Proxy: ${PROXY_HOST}:${PROXY_PORT} (relayed from ${HTTP_GARDEN_SOURCE_IP:-127.0.0.3})  Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}"
    ;;
  http11probe-reverse)
    NEED_PROXY=0
    echo "Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}  Reverse HTTP: 127.0.0.1:${REVERSE_HTTP_PORT}"
    ;;
  http11probe-forward)
    echo "Proxy: ${PROXY_HOST}:${PROXY_PORT} (relayed from ${HTTP11PROBE_SOURCE_IP:-127.0.0.3})  Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}"
    ;;
  testssl-ingress)
    NEED_DASHBOARD=0
    echo "Target: TLS on the proxy port ${PROXY_HOST}:${PROXY_PORT} (no fixtures, no dashboard)"
    ;;
  testssl-reverse)
    NEED_PROXY=0
    echo "Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}  Reverse TLS: 127.0.0.1:${REVERSE_TLS_PORT}"
    ;;
  *)
    echo "Proxy: ${PROXY_HOST}:${PROXY_PORT}  Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}  Reverse TLS: 127.0.0.1:${REVERSE_TLS_PORT}"
    ;;
esac

if [ -n "$CASES" ]; then
  echo "Cases: $CASES"
fi
if [ -n "$EXCLUDE_CASES" ]; then
  echo "Excluding: $EXCLUDE_CASES"
fi

if [ "$NEED_PROXY" = "1" ] && ! check_port "$PROXY_HOST" "$PROXY_PORT"; then
  echo "ERROR: proxy not reachable on ${PROXY_HOST}:${PROXY_PORT}"
  finish 2
fi

if [ "$NEED_DASHBOARD" = "1" ] && ! check_port "$PHOENIX_HOST" "$PHOENIX_PORT"; then
  echo "ERROR: dashboard not reachable on ${PHOENIX_HOST}:${PHOENIX_PORT} (the suite creates its fixtures through the JSON:API)"
  finish 2
fi

# --no-deps-check: the release runner bundle (027) is pre-built and has no
# git binary — the lock check would shell out to git for git-sourced deps.
MIX_ENV="${MIX_ENV:-dev}" \
CONFORMANCE_REPORTS_DIR="$REPORTS_DIR" \
PROXY_HOST="$PROXY_HOST" \
PROXY_PORT="$PROXY_PORT" \
CONFORMANCE_REVERSE_TLS_PORT="$REVERSE_TLS_PORT" \
CONFORMANCE_REVERSE_HTTP_PORT="$REVERSE_HTTP_PORT" \
CONFORMANCE_CASES="$CASES" \
CONFORMANCE_EXCLUDE_CASES="$EXCLUDE_CASES" \
H2SPEC_SECTIONS="$CASES" \
  mix run --no-deps-check --no-start "$SUITE_SCRIPT"
CODE=$?

finish "$CODE"
