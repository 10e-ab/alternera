#!/bin/bash
# Start the Phoenix server with increased file descriptor and listen-queue limits
#
# macOS default soft limit is only 256, which is too low for a proxy server
# handling many concurrent connections. This script increases the limit
# before starting the server, and warns when the kernel caps listen queues
# below the proxy's backlog (128 by default on macOS; see
# scripts/setup_somaxconn.sh).
#
# If the BEAM exits with code 120 (from Observatory RestartWorker calling
# System.halt(120)), the server is automatically restarted. Any other exit
# code (0 for clean quit, Ctrl+C, etc.) stops the script.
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

# Check the kernel's listen-queue cap against the proxy's backlog
#
# The proxy listens with backlog 1024 (Defaults.server_backlog/0), but the
# kernel silently caps every listen queue at somaxconn: 128 by default on
# macOS. A burst of more connections than that overflows the queue, and the
# clients see :econnreset on connect or :closed on their first request; the
# load test's Peak and Overload scenarios fail on it. Raising it needs root,
# so this only checks; scripts/setup_somaxconn.sh raises it once and keeps
# it raised across reboots.
SOMAXCONN_TARGET=1024
case "$(uname -s)" in
    Darwin) SOMAXCONN_KEY=kern.ipc.somaxconn ;;
    Linux) SOMAXCONN_KEY=net.core.somaxconn ;;
    *) SOMAXCONN_KEY="" ;;
esac

if [ -n "$SOMAXCONN_KEY" ]; then
    SOMAXCONN=$(sysctl -n "$SOMAXCONN_KEY" 2>/dev/null || echo 0)

    if [ "$SOMAXCONN" -lt "$SOMAXCONN_TARGET" ]; then
        echo "Warning: the OS lets at most $SOMAXCONN connections wait to be accepted by the proxy"
        echo "         ($SOMAXCONN_KEY=$SOMAXCONN; the proxy is set up for $SOMAXCONN_TARGET)."
        echo "         When more clients connect at once, the extra ones are dropped and fail"
        echo "         with :econnreset or :closed, so load tests above $SOMAXCONN concurrent will fail."
        echo "         To fix it permanently (asks for your sudo password once), run:"
        echo "           ./scripts/setup_somaxconn.sh"
    else
        echo "$SOMAXCONN_KEY is $SOMAXCONN (>= $SOMAXCONN_TARGET)"
    fi
fi

# Start the server with distributed Erlang enabled (required for PerformanceMetrics RPC)
# Wraps in a restart loop: exit code 120 triggers restart, anything else stops.
while true; do
    if [ "$1" = "iex" ]; then
        echo "Starting with iex -S mix phx.server..."
        iex --name alternera_proxy@127.0.0.1 --cookie alternera_proxy_secret -S mix phx.server
    else
        echo "Starting with elixir --name alternera_proxy@127.0.0.1..."
        elixir --name alternera_proxy@127.0.0.1 --cookie alternera_proxy_secret -S mix phx.server
    fi

    EXIT_CODE=$?

    if [ "$EXIT_CODE" -eq 120 ]; then
        echo "Server requested restart (exit code 120), restarting in 5 seconds..."
    else
        echo "Server exited with code $EXIT_CODE, stopping."
        exit "$EXIT_CODE"
    fi
    sleep 5
done
