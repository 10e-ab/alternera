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

# Parse arguments
PROTOCOL=""
SCENARIO=""
MULTIPLIER=""
WARMUP=""
DELAY=""
PAYLOAD=""
METHODS=""
SHOW_SUMMARY=false
LIST_ONLY=false
SKIP_METRICS=false
EXTRA_ARGS=""

show_usage() {
    echo "Usage: $0 <protocol> [options]"
    echo ""
    echo "Protocols:"
    echo "  http      - Test HTTP/1.1 plain text"
    echo "  https     - Test HTTPS with SSL termination"
    echo "  http2     - Test HTTP/2 with multiplexing (both directions)"
    echo "  http1_http2       - Test HTTP/1 inbound → HTTP/2 outbound"
    echo "  http2_http1       - Test HTTP/2 inbound → HTTP/1 outbound"
    echo "  https1_https2     - Test HTTPS/1 inbound → HTTP/2 outbound"
    echo "  https2_https1     - Test HTTPS/2 inbound → HTTP/1 outbound"
    echo "  websocket - Test WebSocket connections (ws://)"
    echo "  http_passthrough  - Test HTTP/1.1 in passthrough mode (no recording)"
    echo "  https_passthrough - Test HTTPS in passthrough mode (no recording)"
    echo ""
    echo "Options:"
    echo "  -s, --scenario <filter>   Run specific scenario(s): 1-5, name, or comma-separated"
    echo "  -m, --multiplier <float>  Multiply request count (e.g., 2.0 doubles requests)"
    echo "  -w, --warmup <rounds>     Run warmup rounds before measuring (uses highest scenario)"
    echo "  -d, --delay <ms>          Add delay between requests in ms (default: 0 = stress test)"
    echo "  -P, --payload <mode>      Payload mode: 'small' (default) or 'large' (MB/s throughput)"
    echo "  -M, --methods <methods>   HTTP methods: get, post, put, patch, delete, or 'all'"
    echo "                            Comma-separated for multiple (default: get)"
    echo "  -S, --summary             Show summary/tips at end of test (default: off)"
    echo "  -n, --no-metrics          Skip PerformanceMetrics collection and reporting"
    echo "  -l, --list                List available scenarios and exit"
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
    echo "  $0 http -d 5                # Realistic load with 5ms delay"
    echo "  $0 http -l                  # List scenarios"
    echo "  $0 https -P large           # Large file throughput test (MB/s)"
    echo "  $0 http -P large -s 1       # Test 1MB file downloads"
    echo "  $0 http -M post             # POST requests only"
    echo "  $0 http -M get,post,put     # GET, POST, and PUT requests"
    echo "  $0 https -M all             # All HTTP methods"
}

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        http|https|http2|http1_http2|http2_http1|https1_https2|https2_https1|websocket|ws|http_passthrough|https_passthrough)
            PROTOCOL="$1"
            # Normalize 'ws' to 'websocket'
            if [[ "$PROTOCOL" == "ws" ]]; then
                PROTOCOL="websocket"
            fi
            shift
            ;;
        -s|--scenario)
            SCENARIO="$2"
            shift 2
            ;;
        -m|--multiplier)
            MULTIPLIER="$2"
            shift 2
            ;;
        -w|--warmup)
            WARMUP="$2"
            shift 2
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

if [ -z "$PROTOCOL" ]; then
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

if [ -n "$DELAY" ]; then
    EXTRA_ARGS="$EXTRA_ARGS --delay $DELAY"
fi

if [ -n "$PAYLOAD" ]; then
    EXTRA_ARGS="$EXTRA_ARGS --payload $PAYLOAD"
fi

if [ -n "$METHODS" ]; then
    EXTRA_ARGS="$EXTRA_ARGS --methods $METHODS"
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
    https1_https2)
        DISPLAY_NAME="HTTPS/1 → HTTP/2 Outbound"
        ;;
    websocket)
        DISPLAY_NAME="WebSocket"
        ;;
    http_passthrough)
        DISPLAY_NAME="HTTP Passthrough"
        ;;
    https_passthrough)
        DISPLAY_NAME="HTTPS Passthrough"
        ;;
esac

# If just listing, run directly and exit
if [ "$LIST_ONLY" = true ]; then
    cd "$PROJECT_DIR"
    elixir load_test/load_test.exs --protocol "$PROTOCOL" $EXTRA_ARGS
    exit 0
fi

echo "=========================================="
echo "  ${DISPLAY_NAME} Load Test"
echo "=========================================="
echo ""
echo "Note: Ensure Phoenix server was started with:"
echo "  ./scripts/start_server.sh"
echo ""

# Reset and enable PerformanceMetrics on the running Phoenix server (unless --no-metrics)
if [ "$SKIP_METRICS" = false ]; then
    echo "Enabling PerformanceMetrics..."
    elixir --name "loadtest_$$@127.0.0.1" --cookie reactive_proxy_secret -e '
      case Node.connect(:"reactive_proxy@127.0.0.1") do
        true ->
          IO.puts("Connected to Phoenix server")

          # Reset first to clear any old metrics
          disable_result = :rpc.call(:"reactive_proxy@127.0.0.1", ReactiveProxy.Telemetry.PerformanceMetrics, :disable, [])
          IO.puts("Disable result: #{inspect(disable_result)}")
          Process.sleep(100)

          enable_result = :rpc.call(:"reactive_proxy@127.0.0.1", ReactiveProxy.Telemetry.PerformanceMetrics, :enable, [])
          IO.puts("Enable result: #{inspect(enable_result)}")

          # Verify the GenServer is running and handlers are attached
          pid = :rpc.call(:"reactive_proxy@127.0.0.1", Process, :whereis, [ReactiveProxy.Telemetry.PerformanceMetrics])
          IO.puts("PerformanceMetrics PID: #{inspect(pid)}")

          # Verify telemetry handlers are attached
          handlers = :rpc.call(:"reactive_proxy@127.0.0.1", :telemetry, :list_handlers, [[]])
          perf_handlers = Enum.filter(handlers, fn h ->
            case h.id do
              id when is_binary(id) -> String.starts_with?(id, "perf-metrics")
              _ -> false
            end
          end)
          IO.puts("Attached perf-metrics handlers: #{length(perf_handlers)}")

        false ->
          IO.puts("ERROR: Could not connect to reactive_proxy@127.0.0.1")
          System.halt(1)
      end
    ' || { echo "Note: Could not connect to Phoenix server for metrics (is it running with --name reactive_proxy@127.0.0.1?)"; exit 1; }
else
    echo "Skipping PerformanceMetrics (--no-metrics)"
fi

# Reset and configure Load Test tenant
echo ""
echo "Resetting Load Test tenant settings..."
elixir --name "loadtest_reset_$$@127.0.0.1" --cookie reactive_proxy_secret -e "
  true = Node.connect(:\"reactive_proxy@127.0.0.1\")
  case :rpc.call(:\"reactive_proxy@127.0.0.1\", ReactiveProxy.Testing.LoadTestSetup, :reset_tenant_settings, []) do
    {:ok, _tenant} ->
      IO.puts(\"✓ Tenant settings reset to defaults\")
    {:error, reason} ->
      IO.puts(\"✗ Failed to reset tenant: #{inspect(reason)}\")
      System.halt(1)
  end
" || { echo "Failed to reset tenant"; exit 1; }

# Configure Load Test tenant for the protocol
echo ""
echo "Configuring Load Test tenant for ${DISPLAY_NAME}..."

# Determine the underlying protocol for passthrough modes
UNDERLYING_PROTOCOL="$PROTOCOL"
if [[ "$PROTOCOL" == "http_passthrough" ]]; then
    UNDERLYING_PROTOCOL="http"
elif [[ "$PROTOCOL" == "https_passthrough" ]]; then
    UNDERLYING_PROTOCOL="https"
fi

elixir --name "loadtest_config_$$@127.0.0.1" --cookie reactive_proxy_secret -e "
  true = Node.connect(:\"reactive_proxy@127.0.0.1\")
  protocol = String.to_atom(\"$UNDERLYING_PROTOCOL\")
  case :rpc.call(:\"reactive_proxy@127.0.0.1\", ReactiveProxy.Testing.LoadTestSetup, :configure_for_protocol, [protocol]) do
    {:ok, _tenant} ->
      IO.puts(\"✓ Tenant configured for #{inspect(protocol)}\")
    {:error, reason} ->
      IO.puts(\"✗ Failed to configure tenant: #{inspect(reason)}\")
      System.halt(1)
  end
" || { echo "Failed to configure tenant"; exit 1; }

# Configure passthrough hosts if this is a passthrough test
if [[ "$PROTOCOL" == "http_passthrough" || "$PROTOCOL" == "https_passthrough" ]]; then
    echo ""
    echo "Configuring passthrough hosts (adding 'localhost' to ignored_hosts)..."
    elixir --name "loadtest_passthrough_$$@127.0.0.1" --cookie reactive_proxy_secret -e "
      true = Node.connect(:\"reactive_proxy@127.0.0.1\")
      protocol = String.to_atom(\"$UNDERLYING_PROTOCOL\")
      hosts = :rpc.call(:\"reactive_proxy@127.0.0.1\", ReactiveProxy.Testing.LoadTestSetup, :generate_passthrough_hosts, [protocol, 100])
      case :rpc.call(:\"reactive_proxy@127.0.0.1\", ReactiveProxy.Testing.LoadTestSetup, :configure_passthrough_hosts, [hosts]) do
        {:ok, _tenant} ->
          IO.puts(\"✓ Passthrough configured: ignored_hosts = #{inspect(hosts)}\")
        {:error, reason} ->
          IO.puts(\"✗ Failed to configure passthrough: #{inspect(reason)}\")
          System.halt(1)
      end
    " || { echo "Failed to configure passthrough"; exit 1; }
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
    elixir load_test/load_test.exs --protocol "$PROTOCOL" $EXTRA_ARGS 2>&1 | tee "$REPORT_FILE"
else
    # Start with distribution enabled so we can connect to Phoenix for report
    elixir --name "loadtest_${$}@127.0.0.1" --cookie reactive_proxy_secret \
        load_test/load_test.exs --protocol "$PROTOCOL" $EXTRA_ARGS 2>&1 | tee "$REPORT_FILE"
fi

# Clear passthrough hosts if this was a passthrough test
if [[ "$PROTOCOL" == "http_passthrough" || "$PROTOCOL" == "https_passthrough" ]]; then
    echo ""
    echo "Clearing passthrough hosts..."
    elixir --name "loadtest_cleanup_$$@127.0.0.1" --cookie reactive_proxy_secret -e "
      true = Node.connect(:\"reactive_proxy@127.0.0.1\")
      case :rpc.call(:\"reactive_proxy@127.0.0.1\", ReactiveProxy.Testing.LoadTestSetup, :clear_passthrough_hosts, []) do
        {:ok, _tenant} ->
          IO.puts(\"✓ Passthrough hosts cleared\")
        {:error, reason} ->
          IO.puts(\"Note: Could not clear passthrough hosts: #{inspect(reason)}\")
      end
    " 2>/dev/null || echo "Note: Could not clear passthrough hosts"
fi

echo ""
echo "Test complete"
echo "Report saved to: $REPORT_FILE"
