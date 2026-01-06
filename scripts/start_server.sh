#!/bin/bash
# Start the Phoenix server with increased file descriptor limits
#
# macOS default soft limit is only 256, which is too low for a proxy server
# handling many concurrent connections. This script increases the limit
# before starting the server.
#
# Usage:
#   ./scripts/start_server.sh          # Start with mix phx.server
#   ./scripts/start_server.sh iex      # Start with iex -S mix phx.server

# Increase file descriptor limit (soft limit)
# 65536 is sufficient for most load testing scenarios
ulimit -n 65536

# Verify the limit was set
FD_LIMIT=$(ulimit -n)
echo "File descriptor limit set to: $FD_LIMIT"

if [ "$FD_LIMIT" -lt 10000 ]; then
    echo "Warning: Could not set high file descriptor limit."
    echo "You may need to run: sudo launchctl limit maxfiles 65536 200000"
    echo "Or add to /etc/launchd.conf: limit maxfiles 65536 200000"
fi

# Start the server with distributed Erlang enabled (required for PerformanceMetrics RPC)
if [ "$1" = "iex" ]; then
    echo "Starting with iex -S mix phx.server..."
    exec iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server
else
    echo "Starting with elixir --name reactive_proxy@127.0.0.1..."
    exec elixir --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server
fi
