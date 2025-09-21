#!/bin/bash

echo "Testing header modification functionality in routing rules"
echo "=========================================================="
echo ""

# Set up proxy
export https_proxy=http://localhost:8888

echo "1. Testing original request without modifications:"
echo "---------------------------------------------------"
curl -k https://httpbin.dev/headers -H "User-Agent: OriginalAgent/1.0" -H "X-Test: original" 2>/dev/null | jq .

echo ""
echo "2. To test header modifications:"
echo "---------------------------------"
echo "Go to http://localhost:4000/routing-rules and update a rule with:"
echo ""
echo "Request Transformations - Headers:"
echo "  Add Headers: {\"X-New-Header\": \"added-value\"}"
echo "  Modify Headers: {\"User-Agent\": \"ModifiedAgent/2.0\"}"
echo "  Remove Headers: X-Test"
echo ""
echo "Response Transformations - Headers:"
echo "  Add Headers: {\"X-Response-New\": \"added-response\"}"
echo "  Modify Headers: {\"Content-Type\": \"application/json; charset=utf-8\"}"
echo "  Remove Headers: Server"
echo ""
echo "Then run this script again to see the changes."