#!/bin/bash

# Test script for slow requests through the proxy
# This creates a request that takes 10 seconds to respond

echo "Testing slow request through proxy..."
echo "This request will take 10 seconds to complete"
echo "Watch the monitor at http://localhost:4000/monitor to see the pending state"
echo ""

# Make a request to httpbin.dev/delay/10 which will delay for 10 seconds
https_proxy=http://localhost:8888 curl -k https://httpbin.dev/delay/10 -v

echo ""
echo "Request completed!"