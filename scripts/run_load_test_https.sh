#!/bin/bash
# Run HTTPS load test with external Bandit mock server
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

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

echo "=========================================="
echo "  HTTPS Load Test"
echo "=========================================="
echo ""
echo "Note: Ensure Phoenix server was started with:"
echo "  ./scripts/start_server.sh"
echo ""

# Set up cleanup function
cleanup() {
    echo ""
    echo "Stopping mock server..."
    if [ ! -z "$MOCK_PID" ]; then
        kill $MOCK_PID 2>/dev/null || true
    fi
}

# Set up signal trap for cleanup on exit/interrupt
trap cleanup INT TERM EXIT

# Start the mock server in background from /tmp to avoid path issues
# Using exec so elixir replaces the subshell and inherits its PID
echo "Starting HTTPS mock server on port 9443..."
(cd /tmp && ulimit -n 65536 2>/dev/null || true; exec elixir "$PROJECT_DIR/scripts/mock_server_https.exs") &
MOCK_PID=$!

# Wait for server to start
sleep 3

# Check if mock server is running
if ! lsof -i :9443 > /dev/null 2>&1; then
    echo "Failed to start mock server on port 9443"
    exit 1
fi

echo "Mock server started (PID: $MOCK_PID)"
echo ""

# Reset and enable PerformanceMetrics on the running Phoenix server
echo "Enabling PerformanceMetrics..."
elixir --name loadtest@127.0.0.1 --cookie reactive_proxy_secret -e '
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

      # Check if telemetry handlers are attached
      handlers = :rpc.call(:"reactive_proxy@127.0.0.1", :telemetry, :list_handlers, [[]])
      perf_handlers = Enum.filter(handlers, fn h ->
        case h.id do
          id when is_binary(id) -> String.starts_with?(id, "perf-metrics")
          _ -> false
        end
      end)
      IO.puts("Attached perf-metrics handlers: #{length(perf_handlers)}")
      Enum.each(perf_handlers, fn h -> IO.puts("  - #{h.id}") end)

    false ->
      IO.puts("ERROR: Could not connect to reactive_proxy@127.0.0.1")
      System.halt(1)
  end
' || { echo "Note: Could not connect to Phoenix server for metrics (is it running with --name reactive_proxy@127.0.0.1?)"; exit 1; }

echo ""
echo "Running HTTPS load test..."
echo "=========================================="

# Run the load test
cd "$PROJECT_DIR"
USE_EXTERNAL_MOCK=true elixir scripts/load_test_https.exs

echo ""
echo "=========================================="
echo "  Performance Report"
echo "=========================================="

# Wait for all telemetry events to be processed
echo "Waiting 10 seconds for metrics to settle..."
sleep 10

# Print PerformanceMetrics report (redirect remote IO to local stdout)
elixir --name loadtest_report@127.0.0.1 --cookie reactive_proxy_secret -e '
  true = Node.connect(:"reactive_proxy@127.0.0.1")
  gl = :erlang.group_leader()
  parent = self()
  ref = make_ref()
  Node.spawn(:"reactive_proxy@127.0.0.1", fn ->
    :erlang.group_leader(gl, self())
    ReactiveProxy.Telemetry.PerformanceMetrics.report()
    send(parent, {:done, ref})
  end)
  receive do
    {:done, ^ref} -> :ok
  after
    10_000 -> IO.puts("Timeout waiting for report")
  end
' 2>/dev/null || echo "Note: Could not retrieve performance report"

echo ""
echo "Test complete"
