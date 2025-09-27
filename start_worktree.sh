#!/bin/bash

echo "===================================================="
echo "Starting HTTP/2 Worktree Phoenix Server"
echo "===================================================="
echo ""
echo "Phoenix will run on port 4001"
echo "Proxy will run on port 8889"
echo ""
echo "To test:"
echo "  Monitor: http://localhost:4001/monitor"
echo "  Proxy: curl -x http://localhost:8889 http://httpbin.org/get"
echo ""
echo "Press Ctrl+C to stop"
echo ""

# Start Phoenix on port 4001, proxy on port 8889
PORT=4001 PROXY_PORT=8889 mix phx.server