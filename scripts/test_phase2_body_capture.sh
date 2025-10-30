#!/bin/bash

# Phase 2 Body Capture Testing Script
# Tests various upload scenarios to verify body capture is working

set -e

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

echo "=========================================="
echo "Phase 2: Body Capture Testing"
echo "=========================================="
echo ""

# Create test data files
echo "Creating test files..."
dd if=/dev/urandom of=/tmp/test_10kb.bin bs=1024 count=10 2>/dev/null
dd if=/dev/urandom of=/tmp/test_100kb.bin bs=1024 count=100 2>/dev/null
dd if=/dev/urandom of=/tmp/test_2mb.bin bs=1048576 count=2 2>/dev/null
dd if=/dev/urandom of=/tmp/test_5mb.bin bs=1048576 count=5 2>/dev/null
echo "Test files created."
echo ""

# Test counter
PASS=0
FAIL=0

run_test() {
    local name="$1"
    local cmd="$2"

    echo -e "${BLUE}Test: $name${NC}"
    echo "Command: $cmd"

    if eval "$cmd" > /tmp/test_output.txt 2>&1; then
        echo -e "${GREEN}✓ PASS${NC}"
        ((PASS++))
    else
        echo -e "${RED}✗ FAIL${NC}"
        echo "Output:"
        cat /tmp/test_output.txt
        ((FAIL++))
    fi
    echo ""
}

# Test 1: Small text POST (should buffer in memory)
run_test "Small text POST (in-memory)" \
    "https_proxy=http://localhost:8888 curl -k -s -X POST -d 'Hello Phase 2 body capture!' https://httpbin.dev/post | grep -q 'Hello Phase 2'"

# Test 2: Medium binary upload (100KB, should buffer in memory)
run_test "Medium binary upload (100KB)" \
    "https_proxy=http://localhost:8888 curl -k -s -X POST -H 'Content-Type: application/octet-stream' --data-binary @/tmp/test_100kb.bin https://httpbin.dev/post -w '\n%{http_code}' | tail -1 | grep -q '^200$'"

# Test 3: Large upload (2MB, should stream with body capture)
run_test "Large upload (2MB, streaming)" \
    "https_proxy=http://localhost:8888 curl -k -s -X POST -H 'Content-Type: application/octet-stream' --data-binary @/tmp/test_2mb.bin https://httpbin.dev/post -w '\n%{http_code}' | tail -1 | grep -q '^200$'"

# Test 4: Chunked transfer encoding
run_test "Chunked transfer encoding" \
    "echo 'Testing chunked encoding with Phase 2' | https_proxy=http://localhost:8888 curl -k -s -X POST -T - https://httpbin.dev/post -w '\n%{http_code}' | tail -1 | grep -q '^200$'"

# Test 5: Very large upload (5MB, should stream with disk storage)
run_test "Very large upload (5MB, disk storage)" \
    "https_proxy=http://localhost:8888 curl -k -s -X POST -H 'Content-Type: application/octet-stream' --data-binary @/tmp/test_5mb.bin https://httpbin.dev/post -w '\n%{http_code}' | tail -1 | grep -q '^200$'"

# Test 6: Multiple sequential uploads (consistency check)
run_test "Sequential uploads (consistency)" \
    "for i in {1..3}; do https_proxy=http://localhost:8888 curl -k -s -X POST -d \"Upload \$i\" https://httpbin.dev/post -w '\n%{http_code}' | tail -1 | grep -q '^200$' || exit 1; done"

# Test 7: HTTP (non-SSL) chunked upload
run_test "HTTP chunked upload (non-SSL)" \
    "echo 'HTTP chunked test' | http_proxy=http://localhost:8888 curl -s -X POST -T - http://httpbin.org/post -w '\n%{http_code}' | tail -1 | grep -q '^200$'"

# Clean up
rm -f /tmp/test_*.bin
rm -f /tmp/test_output.txt

# Summary
echo "=========================================="
echo "Test Results:"
echo -e "${GREEN}PASSED: $PASS${NC}"
echo -e "${RED}FAILED: $FAIL${NC}"
echo "=========================================="

exit $FAIL
