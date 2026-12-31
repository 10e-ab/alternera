#!/bin/bash
# =============================================================================
# Unified Load Test Runner
# =============================================================================
#
# Usage:
#   ./load_test/run_load_test.sh http
#   ./load_test/run_load_test.sh https -s 1,2,3
#   ./load_test/run_load_test.sh http2 -s overload -m 2.0
#
# IMPORTANT: This script needs the Phoenix server to be running with sufficient
# file descriptor limits. macOS defaults to only 256, which is too low.
#
# Before running this script, start the server with:
#   ./scripts/start_server.sh
#
# Or manually set the limit before starting Phoenix:
#   ulimit -n 65536
#   mix phx.server
# =============================================================================

set -e

# Set file descriptor limit
ulimit -n 65536 2>/dev/null || true

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
REPORTS_DIR="$SCRIPT_DIR/reports"

# Ensure reports directory exists
mkdir -p "$REPORTS_DIR"

# Environment variable support for remote testing (with defaults)
PROXY_HOST="${PROXY_HOST:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-8888}"
PHOENIX_HOST="${PHOENIX_HOST:-127.0.0.1}"
PHOENIX_PORT="${PHOENIX_PORT:-4000}"

# Phase 3: API-based configuration (replaces RPC)
# TEST_API_KEY is required for API calls
# Try .load_test_api_key file if TEST_API_KEY env var is not set
TEST_API_KEY="${TEST_API_KEY:-}"
if [ -z "$TEST_API_KEY" ] && [ -f "$PROJECT_DIR/.load_test_api_key" ]; then
  TEST_API_KEY="$(cat "$PROJECT_DIR/.load_test_api_key" | tr -d '[:space:]')"
fi
# LOAD_TEST_TENANT_ID defaults to the "Load Test" tenant ID (from seeds)
LOAD_TEST_TENANT_ID="${LOAD_TEST_TENANT_ID:-}"
API_BASE_URL="${API_BASE_URL:-http://${PHOENIX_HOST}:${PHOENIX_PORT}}"

# Helper function for API calls
api_call() {
  local method="$1"
  local endpoint="$2"
  local data="$3"

  if [ -z "$TEST_API_KEY" ]; then
    echo "ERROR: TEST_API_KEY environment variable not set"
    echo "Please create an API key in the Phoenix UI and set TEST_API_KEY"
    return 1
  fi

  if [ -n "$data" ]; then
    curl -s -X "$method" \
      -H "Authorization: Bearer $TEST_API_KEY" \
      -H "Content-Type: application/json" \
      -d "$data" \
      "${API_BASE_URL}${endpoint}"
  else
    curl -s -X "$method" \
      -H "Authorization: Bearer $TEST_API_KEY" \
      "${API_BASE_URL}${endpoint}"
  fi
}

# Parse arguments
PROTOCOL=""
# 029 secure ingress: the client→proxy leg is an axis of its own, so protocols
# like mtls_proxy_http run BASE_PROTOCOL's traffic over a TLS/mTLS proxy leg.
# PROTOCOL stays the reporting identity (report filenames, Observatory metric
# attribution); BASE_PROTOCOL is what load_test.exs runs.
BASE_PROTOCOL=""
PROXY_INGRESS="none"
SCENARIO=""
MULTIPLIER="${LOAD_TEST_MULTIPLIER:-}"
WARMUP=""
REPLICATES=""
SAMPLER_ARGS=""
PIPELINE_ARGS=""
DELAY=""
PAYLOAD=""
METHODS=""
CORES="${LOAD_TEST_CORES:-}"
SHOW_SUMMARY=false
LIST_ONLY=false
SKIP_METRICS=false
SETUP_NETWORK=false
CLEANUP_NETWORK=false
EXTRA_ARGS=""

# Portable TCP connectivity check: nc if available, otherwise bash /dev/tcp with timeout.
check_port() {
  local host=$1 port=$2
  if command -v nc &>/dev/null; then
    nc -z -w 3 "$host" "$port" 2>/dev/null
  else
    timeout 3 bash -c "echo > /dev/tcp/$1/$2" 2>/dev/null
  fi
}

show_usage() {
    echo "Usage: $0 <protocol> [options]"
    echo ""
    echo "Protocols:"
    echo "  http      - Test HTTP/1.1 plain text"
    echo "  https     - Test HTTPS with SSL termination"
    echo "  http2     - Test HTTP/2 with multiplexing (both directions, TLS)"
    echo "  http2c    - Test HTTP/2 cleartext (h2c, no TLS) — isolates HTTP/2 cost from TLS"
    echo "  http1_http2       - Test HTTP/1 inbound → HTTP/2 outbound"
    echo "  http2_http1       - Test HTTP/2 inbound → HTTP/1 outbound"
    echo "  https1_https2     - Test HTTPS/1 inbound → HTTP/2 outbound"
    echo "  https2_https1     - Test HTTPS/2 inbound → HTTP/1 outbound"
    echo "  websocket         - Test WebSocket connections (ws://)"
    echo "  websocket_tls|wss - Test WebSocket-over-TLS through CONNECT-MITM tunnel (wss://)"
    echo "  http_passthrough  - Test HTTP/1.1 in passthrough mode (no recording)"
    echo "  https_passthrough - Test HTTPS in passthrough mode (no recording)"
    echo ""
    echo "Secure forward proxy (029) — same traffic as 'http', different client→proxy leg."
    echo "Requires the server to run with SECURE_INGRESS_CERTFILE/KEYFILE and PRO=True:"
    echo "  tls_proxy_http    - TLS to the proxy port, source-IP identity"
    echo "                      (compare against 'http' → cost of the TLS leg)"
    echo "  mtls_proxy_http   - TLS to the proxy port + client-certificate identity"
    echo "                      (compare against 'tls_proxy_http' → cost of cert auth)"
    echo ""
    echo "CONNECT through the mTLS leg (TLS-in-TLS on the client side):"
    echo "  mtls_proxy_https_passthrough - tunnel left blind (the control)"
    echo "  mtls_proxy_https  - inner TLS intercepted by the proxy"
    echo "                      (compare against the passthrough → cost of interception)"
    echo "  mtls_proxy_https2 - as above, inner handshake negotiates h2"
    echo "                      (needs the tenant to allow HTTP/2; ALPN is asserted)"
    echo ""
    echo "Options:"
    echo "  -s, --scenario <filter>   Run specific scenario(s): 1-5, name, or comma-separated"
    echo "  -m, --multiplier <float>  Multiply request count (e.g., 2.0 doubles requests)"
    echo "  -w, --warmup <rounds>     Run warmup rounds before measuring (uses highest scenario)"
    echo "  -r, --replicates <n>      Run every scenario n times and report mean ± stddev and the"
    echo "                            paired overhead (default: 1). Use 3+ to compare two builds:"
    echo "                            a single run is within run-to-run noise."
    echo "  -d, --delay <ms>          Add delay between requests in ms (default: 0 = stress test)"
    echo "  -P, --payload <mode>      Payload mode: 'small' (default) or 'large' (MB/s throughput)"
    echo "  -M, --methods <methods>   HTTP methods: get, post, put, patch, delete, or 'all'"
    echo "                            Comma-separated for multiple (default: get)"
    echo "  -c, --cores <n>           Override detected CPU core count for auto-scaling"
    echo "                            Scenarios are tuned for 10 cores and scale down on fewer;"
    echo "                            with small payloads the HTTP protocols also scale up,"
    echo "                            and WebSocket does not scale."
    echo "                            Env: LOAD_TEST_CORES"
    echo "  -S, --summary             Show summary/tips at end of test (default: off)"
    echo "  -n, --no-metrics          Skip PerformanceMetrics collection and reporting"
    echo "  -l, --list                List available scenarios and exit"
    echo ""
    echo "Proxy-node sampling (memory, deepest mailbox, largest process, recording queue),"
    echo "on by default during every proxy phase:"
    echo "  --sample-interval <ms>      Sampling interval (default: 250)"
    echo "  --no-sampler                Do not sample the proxy node"
    echo "  --max-mem-growth-mb <n>     FAIL if peak memory grows more than n MB over baseline"
    echo "  --max-binary-growth-mb <n>  FAIL if peak binary memory grows more than n MB"
    echo "  --max-mailbox <n>           FAIL if any process mailbox exceeds n messages"
    echo "  --max-process-mb <n>        FAIL if any single process exceeds n MB"
    echo "  --max-held-bytes-settled <n>   FAIL if pipelines still hold n+ bytes after cleanup"
    echo "  --max-spool-files-settled <n>  FAIL if more than n pipeline spool files are left"
    echo ""
    echo "Pipeline axes (spec 047): the report label becomes pl-<profile>-<door>-<mode>-<protocol>"
    echo "  --door forward|reverse      Enter by the forward port (default) or the reverse"
    echo "                              listener through a load-reverse.test site (http, https, http2)"
    echo "  --pipeline-profile <name>   none (default), headers, transform:stream, transform:full,"
    echo "                              script:stream, script:full, script:trivial,"
    echo "                              javascript:trivial, javascript:full, lua54:trivial,"
    echo "                              lua54:full, wasm:full (guest ones also with @wasmex),"
    echo "                              branching, request_step, secrets,"
    echo "                              secrets:body, large_body:request, upstream, response_cache,"
    echo "                              json_index:auto, json_index:off, json_index:always"
    echo "  --mode interpreted|compiled Evaluation mode for the profile (default interpreted)"
    echo "  --record-execution on|off   off compiles the profile without execution recording:"
    echo "                              no pipeline_executions rows (compiled only; label gains -noexec)"
    echo "  --large-table shared|stress With -P large: shared (default) is one table for every profile,"
    echo "                              none included; stress is each body profile's own (the L cases;"
    echo "                              label gains -stress)"
    echo "  --held-budget-mb <n>        Cut the held-bytes budget to n MiB for the run (L-3)"
    echo "  --abort-ratio <r>           With -P large and POST/PUT: abort this share of uploads (L-4)"
    echo "  --slow-reader-ms <n>        With -P large: pause n ms after each read through the proxy (L-5)"
    echo "  The profile is installed for the run and removed on exit, also on failure."
    echo ""
    echo "  --setup-network           Add loopback alias 127.0.0.4 (Load Test tenant IP) before running"
    echo "  --cleanup-network         Remove the loopback alias after the test completes"
    echo "  -h, --help                Show this help message"
    echo ""
    echo "Scenarios (1-5):"
    echo "  1. Light load       - Low concurrency baseline"
    echo "  2. Medium load      - Moderate traffic"
    echo "  3. Heavy load       - High concurrency"
    echo "  4. Peak load        - At capacity limit"
    echo "  5. Overload         - Beyond normal capacity"
    echo ""
    echo "Examples:"
    echo "  $0 http                     # Run all scenarios (GET only, stress test)"
    echo "  $0 https -s 3               # Run only heavy load"
    echo "  $0 http2 -s 1,2,3           # Run first 3 scenarios"
    echo "  $0 http -s overload         # Run overload test only"
    echo "  $0 https -m 2.0             # Double all request counts"
    echo "  $0 http2 -s 5 -m 3.0        # Overload with 3x requests"
    echo "  $0 http -w 1                # Run 1 warmup round first"
    echo "  $0 https -s 3 -w 1 -r 3     # Comparable numbers: warmed, 3 replicates"
    echo "  $0 http2 -P large -s 3 --max-binary-growth-mb 256   # Backpressure bound as a gate"
    echo "  $0 http -d 5                # Realistic load with 5ms delay"
    echo "  $0 http -l                  # List scenarios"
    echo "  $0 https -P large           # Large file throughput test (MB/s)"
    echo "  $0 http -P large -s 1       # Test 1MB file downloads"
    echo "  $0 http -M post             # POST requests only"
    echo "  $0 http -M get,post,put     # GET, POST, and PUT requests"
    echo "  $0 https -M all             # All HTTP methods"
    echo "  $0 tls_proxy_http -s 1,3 -w 1   # TLS-to-proxy baseline pair member"
    echo "  $0 mtls_proxy_http -s 1,3 -w 1  # ...and the client-cert variant"
}

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        http|https|http2|http2c|http1_http2|http2_http1|https1_https2|https2_https1|websocket|ws|websocket_tls|wss|http_passthrough|https_passthrough)
            PROTOCOL="$1"
            # Normalize aliases
            if [[ "$PROTOCOL" == "ws" ]]; then
                PROTOCOL="websocket"
            fi
            if [[ "$PROTOCOL" == "wss" ]]; then
                PROTOCOL="websocket_tls"
            fi
            BASE_PROTOCOL="$PROTOCOL"
            shift
            ;;
        tls_proxy_http)
            # Same traffic as `http`, reached over TLS to the proxy port.
            # Identity stays source-IP, so the delta against `http` is the
            # TLS cost and nothing else.
            PROTOCOL="$1"
            BASE_PROTOCOL="http"
            PROXY_INGRESS="tls"
            shift
            ;;
        mtls_proxy_http)
            # As tls_proxy_http, but authenticating with a client certificate
            # instead of source IP — the delta against tls_proxy_http is the
            # client-cert cost.
            PROTOCOL="$1"
            BASE_PROTOCOL="http"
            PROXY_INGRESS="mtls"
            export TEST_AUTH_MODE="cert"
            shift
            ;;
        mtls_proxy_https_passthrough)
            # CONNECT through the mTLS leg, tunnel left blind. The control for
            # mtls_proxy_https: same nested TLS on the client, no interception
            # on the proxy.
            PROTOCOL="$1"
            BASE_PROTOCOL="https_passthrough"
            PROXY_INGRESS="mtls"
            export TEST_AUTH_MODE="cert"
            shift
            ;;
        mtls_proxy_https)
            # CONNECT through the mTLS leg with the inner TLS intercepted —
            # the amendment-5 cb_info transport. Delta against
            # mtls_proxy_https_passthrough is the cost of interception.
            PROTOCOL="$1"
            BASE_PROTOCOL="https"
            PROXY_INGRESS="mtls"
            export TEST_AUTH_MODE="cert"
            shift
            ;;
        mtls_proxy_https2)
            # As mtls_proxy_https, but the inner handshake negotiates h2. The
            # client ASSERTS the negotiated ALPN, since the inner offer comes
            # from the tenant's protocol settings.
            PROTOCOL="$1"
            BASE_PROTOCOL="http2"
            PROXY_INGRESS="mtls"
            export TEST_AUTH_MODE="cert"
            shift
            ;;
        -s|--scenario)
            SCENARIO="$2"
            shift 2
            ;;
        -m|--multiplier)
            MULTIPLIER="$2"
            # Expanded unquoted below: only a plain number, never more options.
            if ! [[ "$MULTIPLIER" =~ ^[0-9]{1,3}(\.[0-9]{1,3})?$ ]]; then
                echo "Error: --multiplier must be a number such as 2 or 0.5, got: $MULTIPLIER" >&2
                exit 1
            fi
            shift 2
            ;;
        -w|--warmup)
            WARMUP="$2"
            shift 2
            ;;
        -r|--replicates)
            REPLICATES="$2"
            shift 2
            ;;
        --door|--pipeline-profile|--mode|--record-execution|--large-table|--held-budget-mb|--abort-ratio|--slow-reader-ms)
            PIPELINE_ARGS="$PIPELINE_ARGS $1 $2"
            shift 2
            ;;
        --sample-interval|--max-mem-growth-mb|--max-binary-growth-mb|--max-mailbox|--max-process-mb|--max-held-bytes-settled|--max-spool-files-settled)
            SAMPLER_ARGS="$SAMPLER_ARGS $1 $2"
            shift 2
            ;;
        --no-sampler)
            SAMPLER_ARGS="$SAMPLER_ARGS --no-sampler"
            shift
            ;;
        -d|--delay)
            DELAY="$2"
            shift 2
            ;;
        -P|--payload)
            PAYLOAD="$2"
            shift 2
            ;;
        -M|--methods)
            METHODS="$2"
            shift 2
            ;;
        -c|--cores)
            CORES="$2"
            shift 2
            ;;
        -S|--summary)
            SHOW_SUMMARY=true
            shift
            ;;
        -l|--list)
            LIST_ONLY=true
            shift
            ;;
        -n|--no-metrics)
            SKIP_METRICS=true
            shift
            ;;
        --setup-network)
            SETUP_NETWORK=true
            shift
            ;;
        --cleanup-network)
            CLEANUP_NETWORK=true
            shift
            ;;
        -h|--help)
            show_usage
            exit 0
            ;;
        *)
            echo "Error: Unknown option '$1'"
            echo ""
            show_usage
            exit 1
            ;;
    esac
done

if [ -z "$PROTOCOL" ] && [ "$SETUP_NETWORK" = false ]; then
    echo "Error: Protocol argument required"
    echo ""
    show_usage
    exit 1
fi

# Build extra arguments for elixir script
if [ -n "$SCENARIO" ]; then
    EXTRA_ARGS="$EXTRA_ARGS --scenario $SCENARIO"
fi

if [ -n "$MULTIPLIER" ]; then
    EXTRA_ARGS="$EXTRA_ARGS --multiplier $MULTIPLIER"
fi

if [ -n "$WARMUP" ]; then
    EXTRA_ARGS="$EXTRA_ARGS --warmup $WARMUP"
fi

if [ -n "$REPLICATES" ]; then
    EXTRA_ARGS="$EXTRA_ARGS --replicates $REPLICATES"
fi

if [ -n "$SAMPLER_ARGS" ]; then
    EXTRA_ARGS="$EXTRA_ARGS$SAMPLER_ARGS"
fi

if [ -n "$PIPELINE_ARGS" ]; then
    EXTRA_ARGS="$EXTRA_ARGS$PIPELINE_ARGS"
fi

if [ -n "$DELAY" ]; then
    EXTRA_ARGS="$EXTRA_ARGS --delay $DELAY"
fi

if [ -n "$PAYLOAD" ]; then
    EXTRA_ARGS="$EXTRA_ARGS --payload $PAYLOAD"
fi

if [ -n "$METHODS" ]; then
    EXTRA_ARGS="$EXTRA_ARGS --methods $METHODS"
fi

if [ -n "$CORES" ]; then
    EXTRA_ARGS="$EXTRA_ARGS --cores $CORES"
fi

if [ "$SHOW_SUMMARY" = true ]; then
    EXTRA_ARGS="$EXTRA_ARGS --summary"
fi

if [ "$LIST_ONLY" = true ]; then
    EXTRA_ARGS="$EXTRA_ARGS --list"
fi

# Format protocol for display
case "$PROTOCOL" in
    http)
        DISPLAY_NAME="HTTP"
        ;;
    https)
        DISPLAY_NAME="HTTPS"
        ;;
    http2)
        DISPLAY_NAME="HTTP/2"
        ;;
    http2c)
        DISPLAY_NAME="HTTP/2 Cleartext (h2c)"
        ;;
    https1_https2)
        DISPLAY_NAME="HTTPS/1 → HTTP/2 Outbound"
        ;;
    websocket)
        DISPLAY_NAME="WebSocket"
        ;;
    websocket_tls)
        DISPLAY_NAME="WebSocket TLS (wss)"
        ;;
    http_passthrough)
        DISPLAY_NAME="HTTP Passthrough"
        ;;
    https_passthrough)
        DISPLAY_NAME="HTTPS Passthrough"
        ;;
    tls_proxy_http)
        DISPLAY_NAME="HTTP over TLS to Proxy"
        ;;
    mtls_proxy_http)
        DISPLAY_NAME="HTTP over mTLS to Proxy"
        ;;
    mtls_proxy_https_passthrough)
        DISPLAY_NAME="HTTPS Tunnel over mTLS to Proxy (passthrough)"
        ;;
    mtls_proxy_https)
        DISPLAY_NAME="HTTPS Tunnel over mTLS to Proxy (intercepted)"
        ;;
    mtls_proxy_https2)
        DISPLAY_NAME="HTTP/2 Tunnel over mTLS to Proxy (intercepted)"
        ;;
esac

# Args that carry the ingress axis into load_test.exs. --label keeps the
# report named after PROTOCOL (not BASE_PROTOCOL), which is what the
# Observatory matches metrics on.
INGRESS_ARGS=""
if [ "$PROXY_INGRESS" != "none" ]; then
    INGRESS_ARGS="--proxy-ingress $PROXY_INGRESS --label $PROTOCOL"
fi

# If just listing, run directly and exit
if [ "$LIST_ONLY" = true ]; then
    cd "$PROJECT_DIR"
    elixir load_test/load_test.exs --protocol "$BASE_PROTOCOL" $INGRESS_ARGS $EXTRA_ARGS
    exit 0
fi

echo "=========================================="
echo "  ${DISPLAY_NAME} Load Test"
echo "=========================================="
echo ""
echo "Note: Ensure Phoenix server was started with:"
echo "  ./scripts/start_server.sh"
echo ""

# Setup loopback alias for Load Test tenant (127.0.0.4) if requested
if [ "$SETUP_NETWORK" = true ]; then
    echo "Setting up loopback alias for Load Test tenant (127.0.0.4)..."
    NETWORK_SCRIPT="$PROJECT_DIR/system_test/support/setup_test_network.sh"
    if [ -f "$NETWORK_SCRIPT" ]; then
        sudo bash "$NETWORK_SCRIPT"
        echo "✓ Loopback alias configured"
    else
        echo "ERROR: Network setup script not found at $NETWORK_SCRIPT"
        exit 1
    fi
    exit 0
fi

# Verify the Load Test tenant's source IP works — but ONLY for the identity
# modes that actually bind on it.
#
# Listed by what needs the alias, not by what doesn't: every other mode carries
# its own identity (basic = minted credentials, cert = the client certificate,
# none = something in front of the proxy authenticates for us), and demanding a
# source IP there fails runs that were never going to use one. The mtls_proxy_*
# protocols set TEST_AUTH_MODE=cert above, overriding whatever the caller
# passed in — an allow-list of skippable modes silently stopped covering them.
LOAD_TEST_IP="127.0.0.4"

# Does the loopback alias itself exist? Distinct from "is the proxy reachable
# there" — conflating the two blames a missing alias for an unrelated outage.
alias_exists() {
    case "$(uname -s)" in
        Darwin) ifconfig lo0 2>/dev/null | grep -q "$LOAD_TEST_IP" ;;
        Linux) ip addr show lo 2>/dev/null | grep -q "$LOAD_TEST_IP" ;;
        *) return 1 ;;
    esac
}

if [ "$TEST_AUTH_MODE" != "ip" ] && [ "$TEST_AUTH_MODE" != "auto" ] && [ -n "$TEST_AUTH_MODE" ]; then
    echo "✓ ${TEST_AUTH_MODE} identity mode - skipping $LOAD_TEST_IP loopback check"
elif check_port "$LOAD_TEST_IP" "$PROXY_PORT"; then
    : # reachable — proxy is listening on this IP
elif alias_exists; then
    # The alias is present, so this is not a networking-setup problem: nothing
    # is accepting connections at that address:port. Adding the alias again
    # would not help, so do not offer it.
    echo ""
    echo "ERROR: the proxy is not reachable at $LOAD_TEST_IP:$PROXY_PORT."
    echo "The loopback alias $LOAD_TEST_IP exists, so this is not a network setup issue."
    echo ""
    echo "Check that:"
    echo "  - the proxy is running and finished booting"
    echo "  - it listens on $LOAD_TEST_IP (a listener bound only to 127.0.0.1 will not do)"
    echo "  - PROXY_PORT ($PROXY_PORT) is the port it actually listens on"
    exit 1
else
    echo ""
    echo "ERROR: loopback alias $LOAD_TEST_IP is missing."
    echo "The Load Test tenant binds on this source IP in '${TEST_AUTH_MODE:-auto}' identity mode."
    echo ""

    # Only offer the interactive fix when there is someone to answer. Under the
    # Observatory (or any headless runner) stdin is not a terminal: `read` would
    # take EOF as "yes" and hand sudo a password prompt it cannot satisfy,
    # burying the real cause under a sudo error.
    if [ ! -t 0 ]; then
        echo "Not running interactively - fix it with:"
        echo "  sudo ifconfig lo0 alias $LOAD_TEST_IP up"
        echo "  # or: $0 --setup-network $PROTOCOL"
        echo ""
        echo "Alternatively, give the target an identity that does not bind on a"
        echo "source IP (basic, cert, or none) - see TEST_AUTH_MODE."
        exit 1
    fi

    printf "Set it up now? [Y/n] "
    read -r answer
    case "$answer" in
        [nN]*)
            echo "Aborted. Run manually:"
            echo "  sudo ifconfig lo0 alias $LOAD_TEST_IP up"
            echo "  # or: $0 --setup-network $PROTOCOL"
            exit 1
            ;;
        *)
            echo "Setting up loopback alias..."
            if sudo ifconfig lo0 alias $LOAD_TEST_IP up; then
                echo "✓ Loopback alias $LOAD_TEST_IP configured"
            else
                echo "✗ Failed to configure loopback alias. Try:"
                echo "  $0 --setup-network $PROTOCOL"
                exit 1
            fi
            ;;
    esac
fi

# Reset and enable PerformanceMetrics on the running Phoenix server (unless --no-metrics)
if [ "$SKIP_METRICS" = false ]; then
    echo "Enabling PerformanceMetrics via API..."

    # Disable first to clear any old metrics
    api_call POST "/api/test/metrics/disable" "" > /dev/null
    sleep 0.1

    # Enable metrics
    result=$(api_call POST "/api/test/metrics/enable" "")
    if echo "$result" | grep -q '"success":true'; then
        echo "✓ PerformanceMetrics enabled"
    else
        echo "✗ Failed to enable metrics: $result"
        exit 1
    fi
else
    echo "Skipping PerformanceMetrics (--no-metrics)"
fi

# Get Load Test tenant ID if not set
if [ -z "$LOAD_TEST_TENANT_ID" ]; then
    echo "Looking up Load Test tenant ID..."
    # This requires direct API access or we use a known ID from seeds
    # For now, we'll require LOAD_TEST_TENANT_ID to be set
    echo "ERROR: LOAD_TEST_TENANT_ID environment variable not set"
    echo "Please set it to your Load Test tenant's UUID"
    exit 1
fi

# Reset and configure Load Test tenant
echo ""
echo "Resetting Load Test tenant settings via API..."
result=$(api_call POST "/api/test/tenants/${LOAD_TEST_TENANT_ID}/reset" "")
if echo "$result" | grep -q '"success":true'; then
    echo "✓ Tenant settings reset to defaults"
else
    echo "✗ Failed to reset tenant: $result"
    exit 1
fi

# What load_test.exs sets on the proxy for the run must not outlive it, also
# when it fails or is interrupted: a pipeline profile, the raised limit of
# connections per address and the HTTP/2 stream limits. The reset removes them
# all. load_test.exs resets too on a normal end. An interrupted run is stopped
# first (on macOS it runs in the background, where Ctrl-C does not reach it).
ELIXIR_PID=""
TAIL_PID=""
undo_run() {
    trap - EXIT
    if [ -n "$TAIL_PID" ]; then kill "$TAIL_PID" 2>/dev/null || true; fi
    if [ -n "$ELIXIR_PID" ] && kill "$ELIXIR_PID" 2>/dev/null; then
        wait "$ELIXIR_PID" 2>/dev/null || true
    fi
    local result
    result=$(api_call POST "/api/test/tenants/${LOAD_TEST_TENANT_ID}/reset" "") || true
    if ! echo "$result" | grep -q '"success":true'; then
        echo "✗ Failed to reset the tenant after the run: $result"
    fi
}
trap undo_run EXIT

# Configure Load Test tenant for the protocol
echo ""
echo "Configuring Load Test tenant for ${DISPLAY_NAME} via API..."

# Pass the full protocol to the configure API - the server handles
# mapping combo protocols (e.g., http1_http2) to the correct tenant settings.
# Ingress variants configure the tenant exactly like their base protocol: the
# TLS/mTLS leg is a client-side concern the server has no setting for.
UNDERLYING_PROTOCOL="$BASE_PROTOCOL"

result=$(api_call POST "/api/test/tenants/${LOAD_TEST_TENANT_ID}/configure" "{\"protocol\":\"${UNDERLYING_PROTOCOL}\"}")
if echo "$result" | grep -q '"success":true'; then
    echo "✓ Tenant configured for ${UNDERLYING_PROTOCOL}"
else
    echo "✗ Failed to configure tenant: $result"
    exit 1
fi

# Configure passthrough hosts if this is a passthrough test
if [[ "$BASE_PROTOCOL" == "http_passthrough" || "$BASE_PROTOCOL" == "https_passthrough" ]]; then
    echo ""
    echo "Configuring passthrough hosts (adding 'localhost' to ignored_hosts) via API..."
    # For passthrough, we just need localhost
    result=$(api_call POST "/api/test/tenants/${LOAD_TEST_TENANT_ID}/passthrough" '{"hosts":["localhost"]}')
    if echo "$result" | grep -q '"success":true'; then
        echo "✓ Passthrough configured: ignored_hosts = [localhost]"
    else
        echo "✗ Failed to configure passthrough: $result"
        exit 1
    fi
fi

echo ""
echo "Running ${DISPLAY_NAME} load test (mock servers start automatically)..."
if [ -n "$SCENARIO" ]; then
    echo "  Scenario filter: $SCENARIO"
fi
if [ -n "$MULTIPLIER" ]; then
    echo "  Request multiplier: ${MULTIPLIER}x"
fi
if [ -n "$WARMUP" ]; then
    echo "  Warmup rounds: $WARMUP"
fi
if [ -n "$DELAY" ]; then
    echo "  Delay between requests: ${DELAY}ms"
fi
if [ -n "$PAYLOAD" ]; then
    echo "  Payload mode: $PAYLOAD"
fi
if [ -n "$METHODS" ]; then
    echo "  HTTP methods: $METHODS"
fi
if [ -n "$CORES" ]; then
    echo "  CPU cores override: $CORES"
fi
echo "=========================================="

# Run the load test (mock servers are embedded and auto-cleanup on exit)
# The load test script will print the performance report at the end
cd "$PROJECT_DIR"
ulimit -n 65536 2>/dev/null || true

# Generate report filename with timestamp
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
SCENARIO_SUFFIX=""
if [ -n "$SCENARIO" ]; then
    SCENARIO_SUFFIX="_s${SCENARIO}"
fi
REPORT_FILE="$REPORTS_DIR/${PROTOCOL}${SCENARIO_SUFFIX}_${TIMESTAMP}.log"

echo "Report will be saved to: $REPORT_FILE"
echo ""

# Set env var to control metrics printing in the Elixir script
if [ "$SKIP_METRICS" = true ]; then
    export LOAD_TEST_METRICS=false
fi

# Always start with distribution enabled so we can connect to Phoenix for tenant configuration
# Cookie matches the dev server default; override with PROXY_COOKIE when the
# target node uses a different one (see PROXY_NODE in support/common.exs).
PROXY_COOKIE="${PROXY_COOKIE:-alternera_secret}"
#
# Platform-specific output handling:
# - Linux: `tee` works correctly — pipe closes when elixir exits.
# - macOS: BEAM helper processes (inet_gethost, erl_child_setup) inherit the
#   pipe's write-end and keep it open after elixir exits, causing `tee` to hang
#   indefinitely. Work around by writing to file + `tail -f` for live display.
if [[ "$(uname)" == "Darwin" ]]; then
    touch "$REPORT_FILE"
    elixir --name "loadtest_${$}@127.0.0.1" --cookie "$PROXY_COOKIE" --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
        load_test/load_test.exs --protocol "$BASE_PROTOCOL" $INGRESS_ARGS $EXTRA_ARGS >> "$REPORT_FILE" 2>&1 &
    ELIXIR_PID=$!
    tail -f "$REPORT_FILE" &
    TAIL_PID=$!
    # `|| LOAD_TEST_EXIT=$?` is required: under `set -e` a bare failing `wait`
    # aborts the script before the exit code can be captured, skipping the
    # cleanup and the sentinel line Observatory reads.
    LOAD_TEST_EXIT=0
    wait "$ELIXIR_PID" || LOAD_TEST_EXIT=$?
    # Give tail one poll cycle (~1s on macOS) to flush final output before killing it
    sleep 1
    kill "$TAIL_PID" 2>/dev/null
    wait "$TAIL_PID" 2>/dev/null || true
    ELIXIR_PID=""
    TAIL_PID=""
else
    elixir --name "loadtest_${$}@127.0.0.1" --cookie "$PROXY_COOKIE" --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
        load_test/load_test.exs --protocol "$BASE_PROTOCOL" $INGRESS_ARGS $EXTRA_ARGS 2>&1 | tee "$REPORT_FILE"
    # Safe under `set -e` only because pipefail is off: the pipeline's status is
    # tee's 0, so a failing load test does not abort before this capture. Adding
    # `set -o pipefail` above would need the `|| LOAD_TEST_EXIT=$?` form instead.
    LOAD_TEST_EXIT=${PIPESTATUS[0]}
fi

# Clear passthrough hosts if this was a passthrough test
if [[ "$BASE_PROTOCOL" == "http_passthrough" || "$BASE_PROTOCOL" == "https_passthrough" ]]; then
    echo ""
    echo "Clearing passthrough hosts via API..."
    result=$(api_call POST "/api/test/tenants/${LOAD_TEST_TENANT_ID}/passthrough/clear" "")
    if echo "$result" | grep -q '"success":true'; then
        echo "✓ Passthrough hosts cleared"
    else
        echo "Note: Could not clear passthrough hosts: $result"
    fi
fi

# Before the sentinel below: Observatory starts the next run when it reads it.
undo_run

echo ""
echo "Test complete"
echo "Report saved to: $REPORT_FILE"

# Sentinel marker: Observatory's collect_port_output watches for this to detect
# completion, since Erlang Port {:exit_status} can be delayed on macOS when
# orphan BEAM helper processes keep the pipe's write-end open.
echo "LOAD_TEST_EXIT_CODE:$LOAD_TEST_EXIT"

exit "$LOAD_TEST_EXIT"
