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
        echo "Note: this machine queues at most $SOMAXCONN incoming connections ($SOMAXCONN_KEY);"
        echo "      the proxy is tuned for $SOMAXCONN_TARGET. Everyday use is fine, but a burst of"
        echo "      more than $SOMAXCONN connections at once (e.g. a load test) will see some"
        echo "      dropped with :econnreset or :closed."
        echo "      To raise the limit once and for all (asks for sudo):"
        echo "        ./scripts/setup_somaxconn.sh"
    else
        echo "$SOMAXCONN_KEY is $SOMAXCONN (>= $SOMAXCONN_TARGET)"
    fi
fi

# Start the server with distributed Erlang enabled (required for PerformanceMetrics RPC)
#
# Distribution listens on loopback only. The host part of a node name does not
# choose the listen address: without the kernel flag below the distribution
# port is open on every interface, and the cookie is the one printed in this
# repository, so anyone who could reach the machine could run code on the
# node. rel/env.sh.eex does the same for a single-node release. To cluster
# dev nodes across machines, start the node by hand with your own cookie.
DIST_LOOPBACK="-kernel inet_dist_use_interface {127,0,0,1}"

# epmd likewise, but only when this node is the one that starts it: with an
# epmd already running on every interface, ERL_EPMD_ADDRESS would start a
# second one on loopback that hides the nodes registered with the first.
if command -v epmd >/dev/null 2>&1 && ! epmd -names >/dev/null 2>&1; then
    export ERL_EPMD_ADDRESS=127.0.0.1
fi

# Wraps in a restart loop: exit code 120 triggers restart, anything else stops.
while true; do
    if [ "$1" = "iex" ]; then
        echo "Starting with iex -S mix phx.server..."
        iex --name alternera@127.0.0.1 --cookie alternera_secret --erl "$DIST_LOOPBACK" -S mix phx.server
    else
        echo "Starting with elixir --name alternera@127.0.0.1..."
        elixir --name alternera@127.0.0.1 --cookie alternera_secret --erl "$DIST_LOOPBACK" -S mix phx.server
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
