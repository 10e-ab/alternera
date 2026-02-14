#!/usr/bin/env bash
#
# Security scanning script for ReactiveProxy
# Runs automated security checks and generates a report
#

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
REPORT_DIR="$PROJECT_ROOT/security_reports"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
REPORT_FILE="$REPORT_DIR/security_scan_$TIMESTAMP.txt"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

echo "=================================================="
echo "ReactiveProxy Security Scan"
echo "Started: $(date)"
echo "=================================================="
echo ""

# Create report directory
mkdir -p "$REPORT_DIR"

# Initialize report
{
    echo "ReactiveProxy Security Scan Report"
    echo "Generated: $(date)"
    echo "========================================"
    echo ""
} > "$REPORT_FILE"

# Function to run a check and append to report
run_check() {
    local name=$1
    local command=$2

    echo -e "${YELLOW}Running: $name${NC}"
    echo "----------------------------------------" >> "$REPORT_FILE"
    echo "$name" >> "$REPORT_FILE"
    echo "----------------------------------------" >> "$REPORT_FILE"

    if eval "$command" >> "$REPORT_FILE" 2>&1; then
        echo -e "${GREEN}✓ $name completed${NC}"
    else
        echo -e "${RED}✗ $name failed (check report)${NC}"
    fi
    echo "" >> "$REPORT_FILE"
    echo ""
}

# 1. Dependency Audit
run_check "Hex Dependency Audit" "cd $PROJECT_ROOT && mix hex.audit"

# 2. Check for hardcoded secrets
run_check "Hardcoded Secrets Scan" "cd $PROJECT_ROOT && grep -r 'SECRET\|API_KEY\|PASSWORD\|secret.*=' lib/ config/ --include='*.ex' --include='*.exs' || echo 'No obvious hardcoded secrets found'"

# 3. Check for unsafe operations
run_check "Unsafe Operations Scan" "cd $PROJECT_ROOT && grep -r 'System.cmd\|Port.open\|:os.cmd\|Code.eval\|:erlang.binary_to_term' lib/ || echo 'No unsafe operations found'"

# 4. Check for SQL injection risks
run_check "SQL Injection Risk Scan" "cd $PROJECT_ROOT && grep -r 'Repo.query\|fragment(' lib/ || echo 'No obvious SQL injection risks found'"

# 5. Check for sensitive data in Logger calls
run_check "Sensitive Data in Logs" "cd $PROJECT_ROOT && grep -r 'Logger\.' lib/ | grep -i 'password\|token\|secret\|key' || echo 'No obvious sensitive data logging found'"

# 6. Check for raw HTML output (XSS risk)
run_check "XSS Risk Scan" "cd $PROJECT_ROOT && grep -r 'Phoenix.HTML.raw\|raw(' lib/ || echo 'No obvious XSS risks found'"

# 7. Credo static analysis (if available)
if mix help credo >/dev/null 2>&1; then
    run_check "Credo Static Analysis" "cd $PROJECT_ROOT && mix credo --strict"
else
    echo -e "${YELLOW}⚠ Credo not installed (optional)${NC}"
fi

# 8. Check for production debug settings
run_check "Production Config Check" "cd $PROJECT_ROOT && grep -r 'debug.*true\|debug:.*true' config/prod.exs config/runtime.exs || echo 'No debug mode in production config'"

# 9. Check SSL/TLS configuration
run_check "SSL/TLS Configuration" "cd $PROJECT_ROOT && grep -r 'ssl\|tls\|cipher' config/ lib/reactive_proxy/ssl/ || echo 'Check manually'"

# 10. Check for secrets in git history (last 100 commits)
run_check "Git History Secret Scan (last 100 commits)" "cd $PROJECT_ROOT && git log -p -n 100 | grep -i 'password.*=\|secret.*=\|api_key.*=' | head -20 || echo 'No obvious secrets in recent git history'"

# Summary
echo "========================================"
echo "Security Scan Complete!"
echo "Report saved to: $REPORT_FILE"
echo "========================================"
echo ""
echo "Next Steps:"
echo "1. Review the report: cat $REPORT_FILE"
echo "2. Install Sobelow: mix archive.install hex sobelow"
echo "3. Run Sobelow: mix sobelow --config"
echo "4. Review docs/SECURITY_REVIEW_CHECKLIST.md"
echo "5. Run manual penetration tests"
echo ""
