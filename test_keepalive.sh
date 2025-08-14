#!/bin/bash

# Test with curl using keep-alive connections
echo "Testing static.bonniernews.se with keep-alive connections..."

# Multiple requests using the same connection
curl -x http://localhost:8080 \
  https://static.bonniernews.se/ \
  https://static.bonniernews.se/favicon.ico \
  https://static.bonniernews.se/ba/test.jpeg \
  -k -v --http1.1 2>&1 | grep -E "(CONNECT|SSL connection|HTTP/1.1|TLS)"

echo ""
echo "Testing with HTTP/2..."
curl -x http://localhost:8080 \
  https://static.bonniernews.se/ \
  -k -v --http2 2>&1 | grep -E "(CONNECT|SSL connection|HTTP/|ALPN|negotiated)"