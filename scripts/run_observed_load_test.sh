#!/bin/bash
# Run load test with telemetry observation
# Usage: ./scripts/run_observed_load_test.sh [load_test_args...]

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

# Enable scheduler wall time for utilization stats
export ERL_FLAGS="+sbt ts"

# Start the observer on the running server
echo "Starting LoadTestObserver on server..."
elixir --name debug@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" -e '
  :rpc.call(:"alternera@127.0.0.1", Alternera.Telemetry.LoadTestObserver, :start_link, [[]])
' 2>/dev/null || echo "Note: Could not start observer (server may not be running with distributed mode)"

# Run the load test
echo "Running load test..."
"$PROJECT_DIR/load_test/run_load_test.sh" "$@"

# Get final stats and stop observer
echo ""
echo "Final observer stats:"
elixir --name debug2@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" -e '
  stats = :rpc.call(:"alternera@127.0.0.1", Alternera.Telemetry.LoadTestObserver, :get_stats, [])
  IO.inspect(stats, label: "Stats", limit: :infinity)
  :rpc.call(:"alternera@127.0.0.1", Alternera.Telemetry.LoadTestObserver, :stop, [])
' 2>/dev/null || echo "Note: Could not get final stats"
