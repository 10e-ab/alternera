#!/bin/bash

# WebSocket Proxy Test using curl
# Tests WebSocket upgrade through the proxy

PROXY_HOST="${1:-localhost}"
PROXY_PORT="${2:-8888}"
TARGET_HOST="${3:-ws.postman-echo.com}"
TARGET_PATH="${4:-/raw}"

echo "🔌 WebSocket Proxy Test"
echo "======================="
echo "Proxy: $PROXY_HOST:$PROXY_PORT"
echo "Target: ws://$TARGET_HOST$TARGET_PATH"
echo ""

# Test WebSocket upgrade request through proxy
echo "📡 Sending WebSocket upgrade request..."
echo ""

curl -v \
  -H "Host: $TARGET_HOST" \
  -H "Upgrade: websocket" \
  -H "Connection: Upgrade" \
  -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" \
  -H "Sec-WebSocket-Version: 13" \
  "http://$PROXY_HOST:$PROXY_PORT$TARGET_PATH"

echo ""
echo "✅ Test complete!"
echo ""
echo "Note: A successful WebSocket upgrade should return:"
echo "  - HTTP/1.1 101 Switching Protocols"
echo "  - Upgrade: websocket"
echo "  - Connection: Upgrade"
echo "  - Sec-WebSocket-Accept: [calculated value]"