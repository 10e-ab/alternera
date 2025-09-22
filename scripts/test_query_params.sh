#!/bin/bash

# Test script to verify query parameters are preserved with routing rules
# This tests the dassault-sapi routing rule with query parameters

echo "Testing query parameter preservation with routing rules..."
echo "==========================================="
echo ""

# Set the proxy
export https_proxy=http://localhost:8888

# Test 1: Simple query parameter
echo "Test 1: Testing dassault-sapi with single query parameter"
echo "Request: https://localhost:8100/dassault-sapi/v1/ping?test=123"
curl -k -s -o /dev/null -w "Status: %{http_code}\n" "https://localhost:8100/dassault-sapi/v1/ping?test=123"
echo ""

# Test 2: Multiple query parameters
echo "Test 2: Testing dassault-sapi with multiple query parameters"
echo "Request: https://localhost:8100/dassault-sapi/v1/data?id=456&name=test&debug=true"
curl -k -s -o /dev/null -w "Status: %{http_code}\n" "https://localhost:8100/dassault-sapi/v1/data?id=456&name=test&debug=true"
echo ""

# Test 3: Query parameters with special characters
echo "Test 3: Testing with URL-encoded query parameters"
echo "Request: https://localhost:8100/dassault-sapi/v1/search?q=hello%20world&limit=10"
curl -k -s -o /dev/null -w "Status: %{http_code}\n" "https://localhost:8100/dassault-sapi/v1/search?q=hello%20world&limit=10"
echo ""

# Test 4: Testing erp-sapi rule as well
echo "Test 4: Testing erp-sapi with query parameters"
echo "Request: https://localhost:8100/erp-sapi/v1/test?param1=value1&param2=value2"
curl -k -s -o /dev/null -w "Status: %{http_code}\n" "https://localhost:8100/erp-sapi/v1/test?param1=value1&param2=value2"
echo ""

echo "==========================================="
echo "Tests complete. Check the monitor at http://localhost:4000/monitor"
echo "to verify that query parameters appear in the transformed requests."