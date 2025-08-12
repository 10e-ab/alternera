#!/bin/bash

# Script to clean up old per-host certificates after switching to wildcard certificates
# Keeps wildcard certificates and removes individual host certificates

CERT_DIR="priv/ssl/certs"

echo "Certificate cleanup script"
echo "========================="
echo ""

# Count total certificates before cleanup
TOTAL_BEFORE=$(ls $CERT_DIR/*.pem 2>/dev/null | wc -l)
echo "Total certificate files before cleanup: $TOTAL_BEFORE"

# Create backup directory
BACKUP_DIR="priv/ssl/certs_backup_$(date +%Y%m%d_%H%M%S)"
echo "Creating backup directory: $BACKUP_DIR"
mkdir -p "$BACKUP_DIR"

# List of patterns to keep
echo ""
echo "Keeping certificates matching these patterns:"
echo "  - wildcard.*"
echo "  - localhost*"
echo "  - 127.0.0.1*"
echo "  - IP addresses"
echo ""

# Move certificates to backup, keeping only wildcards and special cases
for cert in $CERT_DIR/*.pem; do
    if [ -f "$cert" ]; then
        basename_cert=$(basename "$cert")
        
        # Check if this is a certificate we want to keep
        keep=false
        
        # Keep wildcard certificates
        if [[ "$basename_cert" == wildcard.* ]]; then
            keep=true
        fi
        
        # Keep localhost certificates
        if [[ "$basename_cert" == localhost* ]]; then
            keep=true
        fi
        
        # Keep IP address certificates (basic check)
        if [[ "$basename_cert" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+ ]]; then
            keep=true
        fi
        
        # Keep base domain certificates (no subdomain)
        # Count dots in filename (excluding .pem extension)
        name_without_ext="${basename_cert%.pem}"
        name_without_ext="${name_without_ext%-key}"
        dot_count=$(echo "$name_without_ext" | tr -cd '.' | wc -c)
        
        if [ "$dot_count" -eq 1 ]; then
            # Only one dot = base domain like google.com
            keep=true
        fi
        
        if [ "$keep" = false ]; then
            # Move to backup
            mv "$cert" "$BACKUP_DIR/"
            echo "  Backed up: $basename_cert"
        else
            echo "  Keeping: $basename_cert"
        fi
    fi
done

# Count remaining certificates
TOTAL_AFTER=$(ls $CERT_DIR/*.pem 2>/dev/null | wc -l)
REMOVED=$((TOTAL_BEFORE - TOTAL_AFTER))

echo ""
echo "Cleanup complete!"
echo "================="
echo "Certificates before: $TOTAL_BEFORE"
echo "Certificates after: $TOTAL_AFTER"
echo "Certificates removed: $REMOVED"
echo "Backup location: $BACKUP_DIR"
echo ""
echo "To restore backed up certificates, run:"
echo "  mv $BACKUP_DIR/* $CERT_DIR/"
echo ""
echo "To permanently delete the backup, run:"
echo "  rm -rf $BACKUP_DIR"