#!/bin/bash
# Script to regenerate CA certificate with mitmproxy-compatible settings

echo "⚠️  WARNING: This will regenerate your CA certificate!"
echo "You will need to reinstall the new CA cert in your browser/system."
echo ""
read -p "Continue? (y/n) " -n 1 -r
echo ""

if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    echo "Aborted."
    exit 1
fi

# Backup existing certificates
if [ -f "priv/ssl/ca-cert.pem" ]; then
    echo "📦 Backing up existing CA certificate..."
    cp priv/ssl/ca-cert.pem priv/ssl/ca-cert.pem.backup.$(date +%Y%m%d_%H%M%S)
    cp priv/ssl/ca-key.pem priv/ssl/ca-key.pem.backup.$(date +%Y%m%d_%H%M%S)
fi

# Remove old CA files
echo "🗑️  Removing old CA files..."
rm -f priv/ssl/ca-cert.pem
rm -f priv/ssl/ca-key.pem
rm -f priv/ssl/ca-cert.srl

# Clear all generated domain certificates
echo "🗑️  Clearing domain certificates..."
rm -rf priv/ssl/certs/*

echo "🔐 Generating new CA certificate with Extended Key Usage..."

# The Elixir app will regenerate the CA on next start
echo "✅ CA files removed. The new CA will be generated when you start the proxy."
echo ""
echo "Next steps:"
echo "1. Restart the proxy server (mix phx.server)"
echo "2. Install the new CA cert from priv/ssl/ca-cert.pem in your browser/system"
echo "3. Clear browser cache and restart browser"
echo ""
echo "To install the CA certificate:"
echo "  macOS: sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain priv/ssl/ca-cert.pem"
echo "  Or drag priv/ssl/ca-cert.pem to Keychain Access and mark as 'Always Trust'"