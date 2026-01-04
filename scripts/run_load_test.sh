#!/bin/bash
# Run load test with external Bandit mock server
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

# Increase file descriptor limit for the mock server
ulimit -n 65536 2>/dev/null || true

echo "🚀 Starting Bandit mock server..."
echo "================================"
echo "Note: For best results, ensure Phoenix server was started with:"
echo "  ./scripts/start_server.sh"
echo "This ensures sufficient file descriptor limits for high concurrency."
echo ""

# Set up cleanup function
cleanup() {
    echo ""
    echo "🛑 Stopping mock server..."
    if [ ! -z "$MOCK_PID" ]; then
        kill $MOCK_PID 2>/dev/null
    fi
    exit
}

# Set up signal trap for cleanup on exit/interrupt
trap cleanup INT TERM EXIT

# Start the mock server in background
elixir scripts/mock_server.exs &
MOCK_PID=$!

# Wait for server to start
sleep 2

# Check if mock server is running
if ! lsof -i :9999 > /dev/null 2>&1; then
    echo "❌ Failed to start mock server"
    exit 1
fi

echo ""
echo "📊 Running load test comparison..."
echo "================================"

# Run the load test with external server flag
USE_EXTERNAL_MOCK=true elixir scripts/load_test_comparison.exs 2>&1 | \
    grep -v "warning: :protocol option is deprecated" | \
    grep -v "nimble_options" | \
    grep -v "lib/enum.ex" | \
    grep -v "lib/elixir.ex" | \
    grep -v "lib/nimble_options.ex"

# Cleanup will be handled by trap
echo "✅ Test complete"