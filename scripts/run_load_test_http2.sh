#!/bin/bash
# Run HTTP/2 load test with embedded mock server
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
echo "  HTTP/2 Load Test"
echo "=========================================="
echo ""
echo "Note: Ensure Phoenix server was started with:"
echo "  ./scripts/start_server.sh"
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
echo "Running HTTP/2 load test (mock servers start automatically)..."
echo "=========================================="

# Run the load test (mock servers are embedded and auto-cleanup on exit)
cd "$PROJECT_DIR"
ulimit -n 65536 2>/dev/null || true
elixir scripts/load_test_http2.exs

echo ""
echo "=========================================="
echo "  Performance Report"
echo "=========================================="

# Wait for all telemetry events to be processed
echo "Waiting 3 seconds for metrics to settle..."
sleep 3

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
