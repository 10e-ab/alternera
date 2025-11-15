#!/bin/bash

echo "===================================================="
echo "HTTP/2 Worktree Verification"
echo "===================================================="
echo ""

# Check we're in the worktree
if [[ "$PWD" != *"reactive_proxy_phase2_http2"* ]]; then
    echo "⚠️  Please run this from the worktree directory:"
    echo "   cd /Users/johancarlsson/projects/elixir/reactive_proxy_phase2_http2"
    echo ""
fi

echo "1. Checking HTTP/2 implementation files..."
for file in http_client_v2_enhanced.ex protocol_upgrader.ex http2_stream_manager.ex protocol_tracking_enhancement.ex; do
    if [ -f "lib/reactive_proxy/proxy/$file" ]; then
        echo "   ✅ $file"
    else
        echo "   ❌ $file MISSING"
    fi
done
echo ""

echo "2. Checking integration files..."
for file in http_client_adapter.ex http_exchange_recorder.ex http_exchange.ex application.ex; do
    if [ -f "lib/reactive_proxy/proxy/$file" ] || [ -f "lib/reactive_proxy/$file" ]; then
        echo "   ✅ $file"
    else
        echo "   ❌ $file MISSING"
    fi
done
echo ""

echo "3. Checking database migration..."
if ls priv/repo/migrations/*protocol* >/dev/null 2>&1; then
    echo "   ✅ Protocol migration exists"
else
    echo "   ❌ Protocol migration MISSING"
fi
echo ""

echo "4. Checking feature flags in config..."
if grep -q "use_mint_client: true" config/config.exs; then
    echo "   ✅ Mint client enabled"
else
    echo "   ⚠️  Mint client not enabled"
fi

if grep -q "enable_http2: true" config/config.exs; then
    echo "   ✅ HTTP/2 enabled"
else
    echo "   ⚠️  HTTP/2 not enabled"
fi
echo ""

echo "5. Checking compilation..."
mix compile 2>&1 | grep -q "Compilation error" && echo "   ❌ Compilation errors found" || echo "   ✅ Compiles successfully"
echo ""

echo "===================================================="
echo "Setup Instructions"
echo "===================================================="
echo ""
echo "To run the worktree Phoenix server:"
echo "  # Run on different ports to avoid conflicts"
echo "  PORT=4001 PROXY_PORT=8889 mix phx.server"
echo ""
echo "To test HTTP/2:"
echo "  # Test the proxy"
echo "  curl -x http://localhost:8889 http://httpbin.org/get"
echo ""
echo "  # Check the monitor"
echo "  open http://localhost:4001/monitor"
echo ""
echo "  # Run integration tests"
echo "  ./scripts/test_http2_integration.sh"
echo ""