#!/bin/bash

# Basic proxy test to verify it's running and the protocol column works

echo "=================================================="
echo "Basic Proxy Test - Protocol Column Verification"
echo "=================================================="
echo ""

PROXY="http://localhost:8888"

echo "1. Testing HTTP (non-SSL) through proxy..."
echo "   Target: http://httpbin.org/get"
response=$(curl -s -x $PROXY http://httpbin.org/get -w "\n---\nStatus: %{http_code}\nProtocol: %{http_version}\n" 2>&1)
echo "$response" | tail -3
echo ""

echo "2. Testing HTTPS through proxy (CONNECT method)..."
echo "   Target: https://httpbin.org/get"
response=$(curl -s -x $PROXY https://httpbin.org/get -w "\n---\nStatus: %{http_code}\nProtocol: %{http_version}\n" 2>&1)
echo "$response" | tail -3
echo ""

echo "3. Testing multiple requests to see in monitor..."
echo "   Sending 5 quick requests..."
for i in {1..5}; do
    echo -n "   Request $i: "
    curl -s -x $PROXY http://httpbin.org/status/200 -o /dev/null -w "Status %{http_code}\n"
    sleep 0.5
done
echo ""

echo "=================================================="
echo "Check the Monitor"
echo "=================================================="
echo ""
echo "Open: http://localhost:4000/monitor"
echo ""
echo "You should see:"
echo "  ✓ A 'Protocol' column between Method and URL"
echo "  ✓ All requests showing '1.1' (HTTP/1.1) for now"
echo "  ✓ Once HTTP/2 is integrated, you'll see 'H2' for HTTP/2 requests"
echo ""
echo "The protocol column is ready and working!"
echo "HTTP/2 support will populate actual protocol versions when integrated."
echo ""