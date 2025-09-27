#!/bin/bash

# Test script for HTTP/2 integration in ReactiveProxy

echo "===================================================="
echo "HTTP/2 Integration Test for ReactiveProxy"
echo "===================================================="
echo ""

# Check if proxy is running
PROXY_URL="http://localhost:8888"
echo "Testing proxy connection at $PROXY_URL..."

# Test with curl
if ! command -v curl &> /dev/null; then
    echo "Error: curl is not installed"
    exit 1
fi

# Check HTTP/2 support in curl
echo "1. Checking curl HTTP/2 support..."
if curl --version | grep -q "HTTP2"; then
    echo "✓ curl has HTTP/2 support"
else
    echo "✗ curl doesn't have HTTP/2 support"
    echo "  Install with: brew install curl"
    exit 1
fi
echo ""

# Test basic HTTP request through proxy
echo "2. Testing basic HTTP/1.1 request through proxy..."
echo "   Target: http://httpbin.org/get"
response=$(curl -s -x $PROXY_URL http://httpbin.org/get -o /dev/null -w "Status: %{http_code}, Protocol: %{http_version}\n")
echo "   $response"
echo ""

# Test HTTPS with potential HTTP/2 upgrade
echo "3. Testing HTTPS request (potential HTTP/2)..."
echo "   Target: https://www.google.com"
response=$(curl -s --http2 -x $PROXY_URL https://www.google.com -o /dev/null -w "Status: %{http_code}, Protocol: %{http_version}\n" 2>&1)
echo "   $response"
echo ""

# Test known HTTP/2 endpoint
echo "4. Testing known HTTP/2 endpoint..."
echo "   Target: https://http2.pro/api/v1"
response=$(curl -s --http2 -x $PROXY_URL https://http2.pro/api/v1 -o /dev/null -w "Status: %{http_code}, Protocol: %{http_version}\n" 2>&1)
echo "   $response"
echo ""

# Test HTTP/2 multiplexing
echo "5. Testing HTTP/2 multiplexing (5 parallel requests)..."
echo "   Target: https://httpbin.org/delay/1"
START=$(date +%s)
for i in {1..5}; do
    curl -s --http2 -x $PROXY_URL https://httpbin.org/delay/1 -o /dev/null -w "   Request $i: %{http_code} in %{time_total}s\n" &
done
wait
END=$(date +%s)
DIFF=$((END - START))
echo "   Total time: ${DIFF}s"
echo "   (Should be ~1s with multiplexing, ~5s without)"
echo ""

# Check monitor for protocol information
echo "===================================================="
echo "Monitor Verification"
echo "===================================================="
echo ""
echo "Check http://localhost:4001/monitor to see:"
echo "  ✓ Protocol column showing version for each request"
echo "  ✓ 'H2' for HTTP/2 requests"
echo "  ✓ '1.1' for HTTP/1.1 requests"
echo ""

# Test with verbose to see protocol negotiation
echo "6. Verbose test to see protocol negotiation..."
echo "   Target: https://www.cloudflare.com"
echo "   ---"
curl --http2 -x $PROXY_URL https://www.cloudflare.com -I -v 2>&1 | grep -E "(ALPN|HTTP/2|h2|Using HTTP)"
echo ""

echo "===================================================="
echo "Test Complete"
echo "===================================================="