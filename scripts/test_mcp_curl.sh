#!/bin/bash

# Test MCP endpoint with cURL
# First, you need to get an API key from your user account

echo "==================================="
echo "Testing MCP Endpoint with cURL"
echo "==================================="

# Set your API key here (get it from your user account)
API_KEY="your-api-key-here"
BASE_URL="http://localhost:4000/mcp"

echo ""
echo "Note: You need to set a valid API_KEY in this script first!"
echo "You can create an API key through your user account."
echo ""

# Test 1: List available tools
echo "Test 1: List available tools"
echo "-----------------------------"
curl -X POST "$BASE_URL" \
  -H "Authorization: Bearer $API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "jsonrpc": "2.0",
    "method": "tools/list",
    "id": 1
  }' | jq .

echo ""
echo "Test 2: Call get_proxy_requests with no filters"
echo "------------------------------------------------"
curl -X POST "$BASE_URL" \
  -H "Authorization: Bearer $API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "jsonrpc": "2.0",
    "method": "tools/call",
    "params": {
      "name": "get_proxy_requests",
      "arguments": {
        "limit": 5
      }
    },
    "id": 2
  }' | jq .

echo ""
echo "Test 3: Filter by GET method"
echo "-----------------------------"
curl -X POST "$BASE_URL" \
  -H "Authorization: Bearer $API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "jsonrpc": "2.0",
    "method": "tools/call",
    "params": {
      "name": "get_proxy_requests",
      "arguments": {
        "methods": ["GET"],
        "limit": 5
      }
    },
    "id": 3
  }' | jq .

echo ""
echo "Test 4: Filter by URL containing 'api'"
echo "---------------------------------------"
curl -X POST "$BASE_URL" \
  -H "Authorization: Bearer $API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "jsonrpc": "2.0",
    "method": "tools/call",
    "params": {
      "name": "get_proxy_requests",
      "arguments": {
        "url_contains": "api",
        "limit": 5
      }
    },
    "id": 4
  }' | jq .

echo ""
echo "Test 5: Complex filter"
echo "----------------------"
curl -X POST "$BASE_URL" \
  -H "Authorization: Bearer $API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "jsonrpc": "2.0",
    "method": "tools/call",
    "params": {
      "name": "get_proxy_requests",
      "arguments": {
        "methods": ["POST", "PUT"],
        "status": "2xx",
        "headers_contain": "json",
        "response_time_max": 1000,
        "limit": 10
      }
    },
    "id": 5
  }' | jq .