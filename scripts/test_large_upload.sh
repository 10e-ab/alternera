#!/bin/bash
# Test script for large file uploads through the proxy

set -e

PROXY_HOST="localhost"
PROXY_PORT="8888"
TEST_FILE="/tmp/test_upload_file.bin"
TEST_SIZE_MB="${1:-50}"  # Default 50 MB, can override with first argument

echo "========================================="
echo "Large Upload Test Script"
echo "========================================="
echo "Proxy: http://${PROXY_HOST}:${PROXY_PORT}"
echo "Test file size: ${TEST_SIZE_MB} MB"
echo ""

# Create a test file of specified size
echo "Creating test file of ${TEST_SIZE_MB} MB..."
dd if=/dev/urandom of="${TEST_FILE}" bs=1M count=${TEST_SIZE_MB} 2>/dev/null
echo "Test file created: ${TEST_FILE}"
echo ""

# Test 1: Upload with Content-Length (buffered for small files, streamed for large)
echo "Test 1: POST with Content-Length header"
echo "----------------------------------------"
time https_proxy=http://${PROXY_HOST}:${PROXY_PORT} \
  curl -k \
  -X POST \
  -H "Content-Type: application/octet-stream" \
  --data-binary "@${TEST_FILE}" \
  https://httpbin.dev/post \
  -o /dev/null \
  -w "HTTP Status: %{http_code}\nTime: %{time_total}s\n"
echo ""

# Test 2: Upload with chunked transfer encoding (always streamed)
echo "Test 2: POST with chunked transfer encoding"
echo "--------------------------------------------"
time https_proxy=http://${PROXY_HOST}:${PROXY_PORT} \
  curl -k \
  -X POST \
  -H "Content-Type: application/octet-stream" \
  -H "Transfer-Encoding: chunked" \
  --data-binary "@${TEST_FILE}" \
  https://httpbin.dev/post \
  -o /dev/null \
  -w "HTTP Status: %{http_code}\nTime: %{time_total}s\n"
echo ""

# Cleanup
echo "Cleaning up test file..."
rm "${TEST_FILE}"
echo ""

echo "========================================="
echo "Test completed!"
echo "========================================="
echo ""
echo "Check proxy logs for streaming messages:"
echo "  grep -i 'streaming' logs/debug.log | tail -20"
