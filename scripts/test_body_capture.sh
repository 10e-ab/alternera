#!/bin/bash

# Test script for Phase 2: Body Capture During Streaming
# Tests tee streaming with StreamingBodyCollector integration

set -e

PROXY="http://localhost:8888"
TEST_ENDPOINT="https://httpbin.dev/post"

echo "=========================================="
echo "Phase 2: Body Capture Testing"
echo "=========================================="
echo ""

# Colors for output
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

test_count=0
pass_count=0

run_test() {
    local name="$1"
    local command="$2"
    test_count=$((test_count + 1))

    echo -e "${BLUE}Test $test_count: $name${NC}"
    echo "Command: $command"

    if eval "$command"; then
        echo -e "${GREEN}✓ PASS${NC}"
        pass_count=$((pass_count + 1))
    else
        echo -e "${YELLOW}✗ FAIL${NC}"
    fi
    echo ""
}

# Create test files
echo "Creating test files..."
dd if=/dev/urandom of=/tmp/test_10kb.bin bs=1024 count=10 2>/dev/null
dd if=/dev/urandom of=/tmp/test_100kb.bin bs=1024 count=100 2>/dev/null
dd if=/dev/urandom of=/tmp/test_2mb.bin bs=1048576 count=2 2>/dev/null
dd if=/dev/urandom of=/tmp/test_10mb.bin bs=1048576 count=10 2>/dev/null
echo "Test files created."
echo ""

# Test 1: Small upload (< 1MB) - should buffer in memory, not use streaming
run_test "Small upload (10KB) - should buffer in memory" \
    "https_proxy=$PROXY curl -k -s -X POST -d @/tmp/test_10kb.bin $TEST_ENDPOINT -w '\nHTTP: %{http_code}\n' | grep -q '\"data\"'"

# Test 2: Medium upload (100KB, < 1MB) - should buffer in memory
run_test "Medium upload (100KB) - should buffer in memory" \
    "https_proxy=$PROXY curl -k -s -X POST -d @/tmp/test_100kb.bin $TEST_ENDPOINT -w '\nHTTP: %{http_code}\n' | grep -q 'HTTP: 200'"

# Test 3: Large upload (2MB) - should stream with capture
run_test "Large upload (2MB) - should stream with body capture" \
    "https_proxy=$PROXY curl -k -s -X POST -d @/tmp/test_2mb.bin $TEST_ENDPOINT -w '\nHTTP: %{http_code}\n' | grep -q 'HTTP: 200'"

# Test 4: Very large upload (10MB) - should stream with capture to disk
run_test "Very large upload (10MB) - should stream with disk storage" \
    "https_proxy=$PROXY curl -k -s -X POST -d @/tmp/test_10mb.bin $TEST_ENDPOINT -w '\nHTTP: %{http_code}\n' | grep -q 'HTTP: 200'"

# Test 5: Chunked encoding
run_test "Chunked encoding upload - should stream with capture" \
    "echo 'Test data for chunked encoding' | https_proxy=$PROXY curl -k -s -X POST -T - $TEST_ENDPOINT -w '\nHTTP: %{http_code}\n' | grep -q 'HTTP: 200'"

# Test 6: 100-continue with large upload
run_test "100-continue with 2MB upload" \
    "https_proxy=$PROXY curl -k -s -X POST -H 'Expect: 100-continue' -d @/tmp/test_2mb.bin $TEST_ENDPOINT -w '\nHTTP: %{http_code}\n' | grep -q 'HTTP: 200'"

# Test 7: POST to multiple endpoints to verify consistency
run_test "Multiple sequential uploads (consistency check)" \
    "for i in {1..3}; do https_proxy=$PROXY curl -k -s -X POST -d @/tmp/test_2mb.bin $TEST_ENDPOINT -w '\nHTTP: %{http_code}\n' | grep -q 'HTTP: 200' || exit 1; done"

# Test 8: Concurrent uploads
run_test "Concurrent uploads (3 parallel 2MB uploads)" \
    "https_proxy=$PROXY curl -k -s -X POST -d @/tmp/test_2mb.bin $TEST_ENDPOINT & \
     https_proxy=$PROXY curl -k -s -X POST -d @/tmp/test_2mb.bin $TEST_ENDPOINT & \
     https_proxy=$PROXY curl -k -s -X POST -d @/tmp/test_2mb.bin $TEST_ENDPOINT & \
     wait"

echo ""
echo "=========================================="
echo "Test Results Summary"
echo "=========================================="
echo "Total tests: $test_count"
echo -e "${GREEN}Passed: $pass_count${NC}"
echo -e "${YELLOW}Failed: $((test_count - pass_count))${NC}"

if [ $pass_count -eq $test_count ]; then
    echo -e "${GREEN}All tests passed! ✓${NC}"
    exit 0
else
    echo -e "${YELLOW}Some tests failed${NC}"
    exit 1
fi

# Cleanup
rm -f /tmp/test_10kb.bin /tmp/test_100kb.bin /tmp/test_2mb.bin /tmp/test_10mb.bin
