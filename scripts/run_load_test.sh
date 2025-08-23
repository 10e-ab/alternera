#!/bin/bash
# Run load test with external Bandit mock server

echo "🚀 Starting Bandit mock server..."
echo "================================"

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