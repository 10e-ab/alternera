#!/bin/bash

# Test HTTP/2 support through the proxy using curl
# Requires curl with HTTP/2 support (curl --version should show HTTP2)

PROXY_URL="http://localhost:8888"
PROXY_HTTPS="https://localhost:8888"

echo "=================================================="
echo "Testing HTTP/2 Support Through ReactiveProxy"
echo "=================================================="
echo ""

# Check if curl supports HTTP/2
echo "1. Checking curl HTTP/2 support..."
if curl --version | grep -q "HTTP2"; then
    echo "✓ curl has HTTP/2 support"
else
    echo "✗ curl doesn't have HTTP/2 support. Install with: brew install curl --with-nghttp2"
    exit 1
fi
echo ""

# Test direct HTTP/2 connection (without proxy) as baseline
echo "2. Testing direct HTTP/2 connection (baseline)..."
echo "   Target: https://http2.pro/api/v1"
curl -s --http2 -I https://http2.pro/api/v1 -o /dev/null -w "   Protocol: %{http_version}\n   Response: %{http_code}\n   Time: %{time_total}s\n"
echo ""

# Test HTTP/2 through proxy using CONNECT method
echo "3. Testing HTTP/2 through proxy (CONNECT method)..."
echo "   Proxy: $PROXY_URL"
echo "   Target: https://http2.pro/api/v1"
curl -s --http2 -x $PROXY_URL -I https://http2.pro/api/v1 -o /dev/null -w "   Protocol: %{http_version}\n   Response: %{http_code}\n   Time: %{time_total}s\n"
echo ""

# Test HTTP/2 with verbose output to see ALPN negotiation
echo "4. Testing HTTP/2 with ALPN negotiation details..."
echo "   Running verbose test to https://httpbin.dev/get"
echo "   ---"
curl --http2 -x $PROXY_URL https://httpbin.dev/get -v 2>&1 | grep -E "(ALPN|HTTP/2|h2)"
echo ""

# Test h2c (HTTP/2 cleartext) upgrade
echo "5. Testing h2c (HTTP/2 cleartext) upgrade..."
echo "   Target: http://localhost:8888/test (if proxy supports h2c)"
curl --http2-prior-knowledge http://localhost:8888/test -I -s -o /dev/null -w "   Protocol: %{http_version}\n   Response: %{http_code}\n"
echo ""

# Test multiple concurrent requests (HTTP/2 multiplexing)
echo "6. Testing HTTP/2 multiplexing (parallel requests)..."
echo "   Sending 5 concurrent requests through proxy"
START=$(date +%s)
for i in {1..5}; do
    curl -s --http2 -x $PROXY_URL https://httpbin.dev/delay/1 -o /dev/null -w "   Request $i: %{http_code} in %{time_total}s\n" &
done
wait
END=$(date +%s)
DIFF=$((END - START))
echo "   Total time for 5 parallel requests: ${DIFF}s"
echo "   (Should be ~1s with HTTP/2 multiplexing, ~5s with HTTP/1.1)"
echo ""

# Test HTTP/2 server push (if supported)
echo "7. Testing HTTP/2 server push..."
echo "   Target: https://http2.golang.org/serverpush"
curl -s --http2 -x $PROXY_URL https://http2.golang.org/serverpush -o /dev/null -w "   Protocol: %{http_version}\n   Response: %{http_code}\n"
echo ""

# Summary
echo "=================================================="
echo "Summary:"
echo "=================================================="
echo ""
echo "Check the proxy monitor at http://localhost:4000/monitor"
echo "You should see:"
echo "  - Protocol column showing 'H2' for HTTP/2 requests"
echo "  - Protocol column showing '1.1' for HTTP/1.1 requests"
echo "  - CONNECT requests for HTTPS tunneling"
echo ""
echo "Note: If all requests show '1.1', the HTTP/2 implementation"
echo "      needs to be integrated into the proxy server."
echo ""

# Optional: Test with specific HTTP/2 features
echo "Advanced HTTP/2 Features Test Commands:"
echo "----------------------------------------"
echo "# Test with custom headers (HTTP/2 HPACK compression):"
echo "curl --http2 -x $PROXY_URL https://httpbin.dev/headers -H 'X-Custom: value' -H 'X-Another: test'"
echo ""
echo "# Test large header (HTTP/2 flow control):"
echo "curl --http2 -x $PROXY_URL https://httpbin.dev/post -X POST -H 'X-Large: $(printf 'x%.0s' {1..8000})'"
echo ""
echo "# Test streaming response (HTTP/2 DATA frames):"
echo "curl --http2 -x $PROXY_URL https://httpbin.dev/stream/10"
echo ""