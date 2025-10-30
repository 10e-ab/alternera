#!/bin/bash

# Verification script for Phase 2: Body Capture
# Checks database and logs to verify bodies are being captured correctly

set -e

echo "=========================================="
echo "Phase 2: Body Capture Verification"
echo "=========================================="
echo ""

# Colors
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

# Check if proxy is running
if ! pgrep -f "phx.server" > /dev/null; then
    echo -e "${RED}Error: Proxy server is not running${NC}"
    echo "Start with: mix phx.server"
    exit 1
fi

echo -e "${BLUE}1. Checking recent log entries for body collection...${NC}"
echo ""

# Check for streaming with capture logs
if grep -q "streaming with capture" logs/debug.log 2>/dev/null; then
    echo -e "${GREEN}✓${NC} Found 'streaming with capture' log entries"
    echo "Recent entries:"
    grep "streaming with capture" logs/debug.log | tail -3
else
    echo -e "${YELLOW}⚠${NC} No 'streaming with capture' entries found"
    echo "  This is expected if no large uploads (>= 1MB) have been made yet"
fi
echo ""

# Check for body collection completed logs
if grep -q "Body collection completed" logs/debug.log 2>/dev/null; then
    echo -e "${GREEN}✓${NC} Found 'Body collection completed' log entries"
    echo "Recent entries:"
    grep "Body collection completed" logs/debug.log | tail -3
else
    echo -e "${YELLOW}⚠${NC} No 'Body collection completed' entries found"
fi
echo ""

# Check for collection errors/warnings
if grep -q "Body collection error" logs/debug.log 2>/dev/null; then
    echo -e "${RED}✗${NC} Found body collection errors:"
    grep "Body collection error" logs/debug.log | tail -3
    echo ""
fi

if grep -q "Body collection stopped" logs/debug.log 2>/dev/null; then
    echo -e "${YELLOW}⚠${NC} Found collection stopped events (> 100MB uploads):"
    grep "Body collection stopped" logs/debug.log | tail -3
    echo ""
fi

echo -e "${BLUE}2. Checking database for recorded bodies...${NC}"
echo ""

# Query database for recent exchanges with bodies
echo "Querying recent HTTP exchanges..."

# Check for inline bodies (small uploads)
INLINE_COUNT=$(psql -U postgres -h localhost -d reactive_proxy_dev -t -c \
    "SELECT COUNT(*) FROM http_exchanges WHERE request_text_body IS NOT NULL AND request_text_body != '' AND inserted_at > NOW() - INTERVAL '1 hour';" 2>/dev/null || echo "0")

echo -e "Inline bodies (< 64KB) recorded in last hour: ${GREEN}$INLINE_COUNT${NC}"

# Check for file-based bodies (large uploads)
FILE_COUNT=$(psql -U postgres -h localhost -d reactive_proxy_dev -t -c \
    "SELECT COUNT(*) FROM http_exchanges WHERE request_body_file_path IS NOT NULL AND inserted_at > NOW() - INTERVAL '1 hour';" 2>/dev/null || echo "0")

echo -e "File-based bodies (>= 64KB) recorded in last hour: ${GREEN}$FILE_COUNT${NC}"

# Check for streaming placeholders
PLACEHOLDER_COUNT=$(psql -U postgres -h localhost -d reactive_proxy_dev -t -c \
    "SELECT COUNT(*) FROM http_exchanges WHERE request_text_body LIKE '[Streaming upload%' AND inserted_at > NOW() - INTERVAL '1 hour';" 2>/dev/null || echo "0")

echo -e "Streaming placeholders (collection failed/aborted) in last hour: ${YELLOW}$PLACEHOLDER_COUNT${NC}"

echo ""

# Show sample of recent exchanges
echo -e "${BLUE}3. Recent HTTP exchanges (last 5):${NC}"
psql -U postgres -h localhost -d reactive_proxy_dev -c \
    "SELECT
        id,
        method,
        SUBSTRING(url, 1, 50) as url,
        CASE
            WHEN request_text_body IS NOT NULL AND LENGTH(request_text_body) > 0
                THEN CONCAT('inline: ', LENGTH(request_text_body), ' bytes')
            WHEN request_body_file_path IS NOT NULL
                THEN CONCAT('file: ', request_body_file_path)
            ELSE 'no body'
        END as body_storage,
        inserted_at
     FROM http_exchanges
     ORDER BY inserted_at DESC
     LIMIT 5;" 2>/dev/null || echo "Could not query database"

echo ""

# Check for temp files in storage
echo -e "${BLUE}4. Checking body storage directory...${NC}"
STORAGE_DIR="priv/body_storage"

if [ -d "$STORAGE_DIR" ]; then
    FILE_COUNT=$(find "$STORAGE_DIR" -type f | wc -l)
    TOTAL_SIZE=$(du -sh "$STORAGE_DIR" 2>/dev/null | cut -f1)
    echo -e "Body storage files: ${GREEN}$FILE_COUNT${NC}"
    echo -e "Total storage size: ${GREEN}$TOTAL_SIZE${NC}"

    if [ $FILE_COUNT -gt 0 ]; then
        echo "Recent files:"
        find "$STORAGE_DIR" -type f -mtime -1 | head -5
    fi
else
    echo -e "${YELLOW}⚠${NC} Body storage directory not found: $STORAGE_DIR"
fi

echo ""

# Check for orphaned temp files
TEMP_FILES=$(find /tmp -name "proxy_body_*.tmp" 2>/dev/null | wc -l)
if [ $TEMP_FILES -gt 0 ]; then
    echo -e "${YELLOW}⚠${NC} Found $TEMP_FILES orphaned temp files in /tmp"
    echo "  This could indicate collection failures or improper cleanup"
    find /tmp -name "proxy_body_*.tmp" -mtime -1 | head -5
    echo ""
fi

echo "=========================================="
echo "Verification Complete"
echo "=========================================="
echo ""
echo "To run live tests:"
echo "  ./scripts/test_body_capture.sh"
echo ""
echo "To check logs in real-time:"
echo "  tail -f logs/debug.log | grep -i 'body collection\\|streaming with'"
