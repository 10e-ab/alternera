#!/bin/bash

# Simple WebSocket blocking test using curl
# Tests that WebSocket connections are properly blocked when disabled

echo "🧪 Testing WebSocket Blocking Feature"
echo "======================================"
echo ""

# Configuration
PROXY_HOST="localhost"
PROXY_PORT="8888"
TENANT_ID="88db662f-f514-439a-b1cc-11c0c67085bb"  # ACME tenant

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

echo "Test Configuration:"
echo "  Proxy: ${PROXY_HOST}:${PROXY_PORT}"
echo "  Tenant ID: ${TENANT_ID}"
echo ""

# Function to test WebSocket upgrade request
test_websocket_upgrade() {
    local expected=$1
    local status_line

    echo -n "Testing WebSocket upgrade request... "

    # Send a raw WebSocket upgrade request through the proxy
    # Using printf to send exact HTTP request
    status_line=$(printf "GET / HTTP/1.1\r\nHost: echo.websocket.org\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n" | \
        nc ${PROXY_HOST} ${PROXY_PORT} 2>&1 | head -1)

    echo "Response: $status_line"

    if echo "$status_line" | grep -q "403"; then
        if [ "$expected" = "blocked" ]; then
            echo -e "${GREEN}✓ PASS${NC} - WebSocket correctly blocked (403 Forbidden)"
            return 0
        else
            echo -e "${RED}✗ FAIL${NC} - WebSocket blocked but should be allowed"
            cat /tmp/ws_response.txt
            return 1
        fi
    elif echo "$status_line" | grep -q "101"; then
        if [ "$expected" = "allowed" ]; then
            echo -e "${GREEN}✓ PASS${NC} - WebSocket correctly allowed (101 Switching Protocols)"
            return 0
        else
            echo -e "${RED}✗ FAIL${NC} - WebSocket allowed but should be blocked"
            return 1
        fi
    else
        echo -e "${YELLOW}⚠ UNKNOWN${NC} - Unexpected response: $status_line"
        return 2
    fi
}

# Check database for current websocket_enabled status
echo "Step 1: Checking current tenant settings..."
current_status=$(PGPASSWORD=postgres psql -U postgres -h localhost -d reactive_proxy_dev -t -c "SELECT websocket_enabled FROM tenants WHERE id = '${TENANT_ID}';" 2>/dev/null | xargs)

if [ -z "$current_status" ]; then
    echo -e "${RED}ERROR${NC} - Could not query database. Is PostgreSQL running?"
    exit 1
fi

echo "  Current websocket_enabled: ${current_status}"
echo ""

# Test 1: WebSocket should be blocked when disabled
echo "Step 2: Testing with websocket_enabled = false..."
if [ "$current_status" != "f" ]; then
    echo "  Setting websocket_enabled to false..."
    PGPASSWORD=postgres psql -U postgres -h localhost -d reactive_proxy_dev -c "UPDATE tenants SET websocket_enabled = false WHERE id = '${TENANT_ID}';" > /dev/null 2>&1

    # Refresh cache
    echo "  Refreshing settings cache..."
    elixir --name debug@127.0.0.1 --cookie reactive_proxy_secret -e ':rpc.call(:"reactive_proxy@127.0.0.1", ReactiveProxy.SettingsCache, :refresh, [])' > /dev/null 2>&1
    sleep 1
fi

test_websocket_upgrade "blocked"
test1_result=$?
echo ""

# Test 2: WebSocket should be allowed when enabled
echo "Step 3: Testing with websocket_enabled = true..."
echo "  Setting websocket_enabled to true..."
PGPASSWORD=postgres psql -U postgres -h localhost -d reactive_proxy_dev -c "UPDATE tenants SET websocket_enabled = true WHERE id = '${TENANT_ID}';" > /dev/null 2>&1

# Refresh cache
echo "  Refreshing settings cache..."
elixir --name debug@127.0.0.1 --cookie reactive_proxy_secret -e ':rpc.call(:"reactive_proxy@127.0.0.1", ReactiveProxy.SettingsCache, :refresh, [])' > /dev/null 2>&1
sleep 1

test_websocket_upgrade "allowed"
test2_result=$?
echo ""

# Restore original setting
echo "Step 4: Restoring original settings..."
PGPASSWORD=postgres psql -U postgres -h localhost -d reactive_proxy_dev -c "UPDATE tenants SET websocket_enabled = ${current_status} WHERE id = '${TENANT_ID}';" > /dev/null 2>&1
elixir --name debug@127.0.0.1 --cookie reactive_proxy_secret -e ':rpc.call(:"reactive_proxy@127.0.0.1", ReactiveProxy.SettingsCache, :refresh, [])' > /dev/null 2>&1
echo "  Restored websocket_enabled to: ${current_status}"
echo ""

# Summary
echo "======================================"
echo "Test Summary:"
if [ $test1_result -eq 0 ] && [ $test2_result -eq 0 ]; then
    echo -e "${GREEN}✓ All tests passed!${NC}"
    echo ""
    echo "WebSocket blocking is working correctly:"
    echo "  - Requests are blocked (403) when websocket_enabled = false"
    echo "  - Requests are allowed (101) when websocket_enabled = true"
    exit 0
else
    echo -e "${RED}✗ Some tests failed${NC}"
    exit 1
fi
