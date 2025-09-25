#!/bin/bash

# Simple WebSocket test - just check if we get a 101 response
echo "Testing WebSocket upgrade through proxy..."
echo ""

response=$(curl -s -o /dev/null -w "%{http_code}" \
  -H "Host: ws.ifelse.io" \
  -H "Upgrade: websocket" \
  -H "Connection: Upgrade" \
  -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" \
  -H "Sec-WebSocket-Version: 13" \
  "http://localhost:8888/")

echo "Response code: $response"

if [ "$response" = "101" ]; then
  echo "✅ WebSocket upgrade successful!"
else
  echo "❌ WebSocket upgrade failed (expected 101, got $response)"
fi