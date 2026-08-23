#!/bin/bash
#
# Run a protocol-conformance suite against a live ReactiveProxy.
#
# Usage:
#   ./conformance/run_conformance.sh <suite> [--cases "1.* 6.*"] [--exclude-cases "9.*"]
#
# Suites:
#   h2spec-reverse    HTTP/2 (RFC 7540) + HPACK (RFC 7541) — needs the TLS
#                     reverse listener (REVERSE_PROXY_ENABLED=true) and h2spec
#                     or docker. Case patterns are spec sections ("http2/6.5").
#   h2spec-forward    The same 147 assertions through the FORWARD proxy port
#                     over h2c, each case annotated with what the reverse
#                     listener did. Docker only (h2spec has one host flag, and
#                     the split-horizon topology needs two resolutions of it),
#                     plus, on the proxy host: `127.0.0.5 http11probe` in
#                     /etc/hosts, `http11probe` on the SSRF allowlist, and
#                     H2SPEC_SOURCE_IP (default 127.0.0.3) bound to a proxy user
#                     in TEST_TENANT_ID. The preflight names whichever is missing.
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
#   H2SPEC / H2SPEC_SECTIONS         see conformance/suites/h2spec-reverse.exs
#   H2SPEC_PORT / H2SPEC_TARGET_NAME / H2SPEC_RELAY_BIND / H2SPEC_SOURCE_IP /
#   H2SPEC_ORIGIN_IP                 see conformance/suites/h2spec-forward.exs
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
# Before a forward suite starts, the host it reaches the conformance origin
# by is checked: it must RESOLVE on this machine, resolve to the ORIGIN
# (not the relay — that is a loop), and be an address the origin can bind.
# Each failure aborts with the /etc/hosts or `ifconfig` line to add, rather
# than dying a minute later with fixtures already created.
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
      sed -n '2,62p' "$0" | sed 's/^# \{0,1\}//'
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
  echo "ERROR: no suite given (try: h2spec-reverse, h2spec-forward, autobahn-server, autobahn-client, testssl-ingress, testssl-reverse, http11probe-reverse, http11probe-forward, http-garden-reverse, http-garden-forward)"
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

# ── host prerequisites ────────────────────────────────────────────────
#
# The forward suites reach the conformance origin by NAME: the probe's
# `Host` is the address it dialled, and a forward proxy dials `Host`, so
# the proxy host must resolve that name to the origin. Get it wrong and
# the run dies 60+ seconds in, after images have been pulled and fixtures
# created — or worse, resolves to the relay and the proxy dials itself.
# Both are cheap to rule out first.

# Resolve a name the way the OS will. `getent` does not exist on macOS,
# so `dscacheutil` and then python3 stand in for it.
resolve_host() {
  local name=$1
  if command -v getent &>/dev/null; then
    getent hosts "$name" 2>/dev/null | awk '{print $1; exit}'
  elif command -v dscacheutil &>/dev/null; then
    dscacheutil -q host -a name "$name" 2>/dev/null | awk '/^ip_address:/ {print $2; exit}'
  elif command -v python3 &>/dev/null; then
    python3 -c 'import socket,sys
try:
    print(socket.gethostbyname(sys.argv[1]))
except OSError:
    pass' "$name"
  fi
}

# Can this address be BOUND here? That is the actual prerequisite — the
# runner binds the origin to it and source-binds the relay from it — and
# it is exactly what fails when a loopback alias is missing. Preferred
# over ping, which answers a different question (routing, not
# assignment); ping is the fallback where python3 is absent.
check_address() {
  local ip=$1
  if command -v python3 &>/dev/null; then
    python3 -c 'import socket,sys
s = socket.socket()
try:
    s.bind((sys.argv[1], 0))
except OSError:
    sys.exit(1)
finally:
    s.close()' "$ip"
  elif [ "$(uname -s)" = "Darwin" ]; then
    ping -c 1 -t 2 "$ip" &>/dev/null
  else
    ping -c 1 -W 2 "$ip" &>/dev/null
  fi
}

require_host() {
  local name=$1 expected=$2 resolved
  resolved="$(resolve_host "$name")"

  if [ -z "$resolved" ]; then
    echo "ERROR: the host '$name' does not resolve on this machine, and this suite"
    echo "       needs it to reach the conformance origin. Add it to /etc/hosts:"
    echo "         sudo sh -c 'echo \"$expected $name\" >> /etc/hosts'"
    finish 2
  fi

  if [ "$resolved" != "$expected" ]; then
    echo "ERROR: the host '$name' resolves to $resolved, but this suite needs $expected."
    echo "       The PROXY dials this name and must reach the conformance origin. If it"
    echo "       points at the relay instead, the proxy dials itself — the loop this"
    echo "       topology exists to avoid. Fix the /etc/hosts entry:  $expected $name"
    finish 2
  fi

  if ! check_address "$resolved"; then
    echo "ERROR: $resolved ($name) cannot be bound on this machine, so the origin has"
    echo "       nowhere to listen. On macOS the alias has to be brought up after every"
    echo "       reboot:  sudo ifconfig lo0 alias $resolved up"
    finish 2
  fi

  echo "Host: $name -> $resolved"
}

require_address() {
  local ip=$1 what=$2
  if ! check_address "$ip"; then
    echo "ERROR: $ip ($what) cannot be bound on this machine."
    echo "       On macOS:  sudo ifconfig lo0 alias $ip up"
    finish 2
  fi
  echo "Address: $ip ($what)"
}

# What each suite actually needs to be reachable before it starts. The
# testssl suites are the reason this is per-suite rather than a fixed pair:
# testssl-ingress scans the proxy port itself and creates no fixtures, so
# requiring a dashboard would refuse a run that would have worked.
NEED_PROXY=1
NEED_DASHBOARD=1
# `name=address` pairs the PROXY host must resolve, and bare addresses
# that must be bindable. Only the forward suites need either.
REQUIRE_HOSTS=""
REQUIRE_ADDRS=""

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
    # `a` is the corpus host and is NOT renameable — `Host: a` is authored
    # into the payload bytes (see HttpGardenCorpus). The echo is published
    # on 127.0.0.1:80, which is what the name must reach.
    REQUIRE_HOSTS="a=127.0.0.1"
    REQUIRE_ADDRS="${HTTP_GARDEN_SOURCE_IP:-127.0.0.3}"
    echo "Proxy: ${PROXY_HOST}:${PROXY_PORT} (relayed from ${HTTP_GARDEN_SOURCE_IP:-127.0.0.3})  Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}"
    ;;
  h2spec-forward)
    # The split-horizon name is shared with the Http11Probe forward suite
    # (one /etc/hosts line, one allowlist entry, two suites) — see the
    # H2specRunner moduledoc.
    REQUIRE_HOSTS="${H2SPEC_TARGET_NAME:-http11probe}=${H2SPEC_ORIGIN_IP:-127.0.0.5}"
    REQUIRE_ADDRS="${H2SPEC_SOURCE_IP:-127.0.0.3}"
    echo "Proxy: ${PROXY_HOST}:${PROXY_PORT} (h2c, relayed from ${H2SPEC_SOURCE_IP:-127.0.0.3})  Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}"
    ;;
  http11probe-reverse)
    NEED_PROXY=0
    echo "Dashboard: ${PHOENIX_HOST}:${PHOENIX_PORT}  Reverse HTTP: 127.0.0.1:${REVERSE_HTTP_PORT}"
    ;;
  http11probe-forward)
    REQUIRE_HOSTS="${HTTP11PROBE_TARGET_NAME:-http11probe}=${HTTP11PROBE_ORIGIN_IP:-127.0.0.5}"
    REQUIRE_ADDRS="${HTTP11PROBE_SOURCE_IP:-127.0.0.3}"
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

for pair in $REQUIRE_HOSTS; do
  require_host "${pair%%=*}" "${pair#*=}"
done

for addr in $REQUIRE_ADDRS; do
  require_address "$addr" "the relay's source address"
done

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
