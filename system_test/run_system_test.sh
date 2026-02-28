#!/bin/bash
#
# Run system tests for ReactiveProxy
#
# Usage:
#   ./system_test/run_system_test.sh [options] [test_files...]
#
# Options:
#   --setup-network    Setup loopback aliases before running tests
#   --cleanup-network  Cleanup loopback aliases after running tests
#   --all              Run all system tests
#   --skip-loopback    Skip tests requiring loopback aliases
#   -n, --notify       Enable ntfy.sh notifications when done (requires NTFY_TOPIC env var or --ntfy)
#   --ntfy TOPIC       Set ntfy.sh topic (implies --notify)
#   --help             Show this help message
#
# Examples:
#   ./system_test/run_system_test.sh                              # Run all tests (auto-discovered)
#   ./system_test/run_system_test.sh --setup-network              # Setup network and run tests
#   ./system_test/run_system_test.sh system_test/proxy_authentication_test.exs  # Run specific test file
#
# Note: Test files are auto-discovered from system_test/*_test.exs
#       To exclude a file, add it to EXCLUDED_FILES in this script
#

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPORTS_DIR="$SCRIPT_DIR/reports"

# Ensure reports directory exists
mkdir -p "$REPORTS_DIR"

# Environment variable support for remote testing (with defaults)
PROXY_HOST="${PROXY_HOST:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-8888}"
PHOENIX_HOST="${PHOENIX_HOST:-127.0.0.1}"
PHOENIX_PORT="${PHOENIX_PORT:-4000}"

SETUP_NETWORK=false
CLEANUP_NETWORK=false
SKIP_LOOPBACK=false
RUN_ALL=false
NOTIFY=false
NTFY_TOPIC="${NTFY_TOPIC:-}"
TEST_FILES=()

# Parse arguments
while [[ $# -gt 0 ]]; do
  case $1 in
    --setup-network)
      SETUP_NETWORK=true
      shift
      ;;
    --cleanup-network)
      CLEANUP_NETWORK=true
      shift
      ;;
    --all)
      RUN_ALL=true
      shift
      ;;
    --skip-loopback)
      SKIP_LOOPBACK=true
      shift
      ;;
    -n|--notify)
      NOTIFY=true
      shift
      ;;
    --ntfy)
      NOTIFY=true
      NTFY_TOPIC="$2"
      shift 2
      ;;
    --ntfy=*)
      NOTIFY=true
      NTFY_TOPIC="${1#*=}"
      shift
      ;;
    --help)
      head -n 20 "$0" | tail -n 18
      exit 0
      ;;
    *)
      TEST_FILES+=("$1")
      shift
      ;;
  esac
done

cd "$PROJECT_DIR"

# Check if proxy is running
echo "Checking proxy server status..."
if ! nc -z "$PROXY_HOST" "$PROXY_PORT" 2>/dev/null; then
  echo "Error: Proxy server not running on ${PROXY_HOST}:${PROXY_PORT}"
  echo ""
  echo "Please start the server first:"
  echo "  iex -S mix phx.server"
  echo ""
  exit 1
fi
echo "✓ Proxy server is running on ${PROXY_HOST}:${PROXY_PORT}"

# Check if Phoenix is running
if nc -z "$PHOENIX_HOST" "$PHOENIX_PORT" 2>/dev/null; then
  echo "✓ Phoenix server is running on ${PHOENIX_HOST}:${PHOENIX_PORT}"

  # Check if test mode is enabled (required for compiled rules, rate limiting, and other test endpoints)
  # Without auth, test endpoints return 403 (test mode off) or 401 (test mode on, auth needed)
  TEST_MODE_STATUS=$(curl -s -o /dev/null -w "%{http_code}" "http://${PHOENIX_HOST}:${PHOENIX_PORT}/api/test/exchanges" 2>/dev/null || echo "000")
  if [ "$TEST_MODE_STATUS" = "403" ]; then
    echo "⚠ TEST_MODE_ENABLED is not set — tests requiring test API endpoints will fail (compiled rules, rate limiting, etc.)"
    echo "  Restart the server with: TEST_MODE_ENABLED=true iex -S mix phx.server"
  else
    echo "✓ Test mode is enabled"
  fi
else
  echo "⚠ Phoenix server not detected on ${PHOENIX_HOST}:${PHOENIX_PORT} (may not be needed for all tests)"
fi

# Setup loopback aliases if requested
if [ "$SETUP_NETWORK" = true ]; then
  echo ""
  echo "Setting up loopback aliases..."
  if [ -f "system_test/support/setup_test_network.sh" ]; then
    sudo bash system_test/support/setup_test_network.sh
    echo "✓ Loopback aliases configured"
  else
    echo "⚠ Network setup script not found at system_test/support/setup_test_network.sh"
  fi
fi

# Files to exclude from auto-discovery (add debug/utility scripts here)
EXCLUDED_FILES=(
  # Example: "debug_something_test.exs"
)

# Build test file list
if [ "$RUN_ALL" = true ] || [ ${#TEST_FILES[@]} -eq 0 ]; then
  # Auto-discover all *_test.exs files in system_test/
  echo "Auto-discovering test files..."
  while IFS= read -r -d '' file; do
    filename=$(basename "$file")
    # Check if file is in exclusion list
    excluded=false
    for excl in "${EXCLUDED_FILES[@]}"; do
      if [ "$filename" = "$excl" ]; then
        excluded=true
        break
      fi
    done
    if [ "$excluded" = false ]; then
      TEST_FILES+=("$file")
    fi
  done < <(find system_test -maxdepth 1 -name "*_test.exs" -print0 | sort -z)
  echo "Found ${#TEST_FILES[@]} test files (excluding ${#EXCLUDED_FILES[@]} debug files)"
fi

# Validate that all specified test files exist
VALID_TEST_FILES=()
for file in "${TEST_FILES[@]}"; do
  if [ -f "$file" ]; then
    VALID_TEST_FILES+=("$file")
  else
    echo "⚠ Skipping non-existent file: $file"
  fi
done
TEST_FILES=("${VALID_TEST_FILES[@]}")

# Generate report filename with timestamp
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
REPORT_FILE="$REPORTS_DIR/system_test_${TIMESTAMP}.log"

echo ""
echo "Running system tests..."
echo "Report will be saved to: $REPORT_FILE"
echo "======================="

# Redirect all output to both console and report file
exec > >(tee -a "$REPORT_FILE") 2>&1

# Log header to report
echo "System Tests Report - $(date)"
echo "=============================="
echo ""

FAILED_TESTS=()
PASSED_TESTS=()

# Counters for individual tests
TOTAL_TESTS=0
TOTAL_FAILURES=0
TOTAL_SKIPPED=0

# Disable exit on error for the test loop so we can track failures
set +e

for test_file in "${TEST_FILES[@]}"; do
  if [ ! -f "$test_file" ]; then
    echo "⚠ Skipping non-existent file: $test_file"
    continue
  fi

  echo ""
  echo "Running: $test_file"
  echo "---"

  # Build exclude tags
  EXCLUDE_TAGS=""
  if [ "$SKIP_LOOPBACK" = true ]; then
    EXCLUDE_TAGS="--exclude requires_loopback_aliases"
  fi

  # Run the test file and capture output to parse test counts
  # We use MIX_ENV=dev since system tests run against the dev database
  # Use `mix run --no-start` to load code without starting the app (proxy already running)
  TEST_OUTPUT=$(MIX_ENV=dev mix run --no-start "$test_file" $EXCLUDE_TAGS 2>&1)
  TEST_EXIT_CODE=$?

  # Print the output
  echo "$TEST_OUTPUT"

  # Parse test counts from output (e.g., "20 tests, 0 failures, 1 skipped" or "20 tests, 0 failures")
  if [[ "$TEST_OUTPUT" =~ ([0-9]+)\ tests?,\ ([0-9]+)\ failures? ]]; then
    FILE_TESTS="${BASH_REMATCH[1]}"
    FILE_FAILURES="${BASH_REMATCH[2]}"
    TOTAL_TESTS=$((TOTAL_TESTS + FILE_TESTS))
    TOTAL_FAILURES=$((TOTAL_FAILURES + FILE_FAILURES))

    # Check for skipped tests
    if [[ "$TEST_OUTPUT" =~ ([0-9]+)\ skipped ]]; then
      FILE_SKIPPED="${BASH_REMATCH[1]}"
      TOTAL_SKIPPED=$((TOTAL_SKIPPED + FILE_SKIPPED))
    fi

    # Check for invalid tests (setup_all failures)
    if [[ "$TEST_OUTPUT" =~ ([0-9]+)\ invalid ]]; then
      FILE_INVALID="${BASH_REMATCH[1]}"
      # Count invalid tests as failures for reporting purposes
      TOTAL_FAILURES=$((TOTAL_FAILURES + FILE_INVALID))
    fi
  fi

  if [ $TEST_EXIT_CODE -eq 0 ]; then
    PASSED_TESTS+=("$test_file")
    echo "✓ PASSED: $test_file"
  else
    FAILED_TESTS+=("$test_file")
    echo "✗ FAILED: $test_file"
  fi
done

# Re-enable exit on error
set -e

# Cleanup loopback aliases if requested
if [ "$CLEANUP_NETWORK" = true ]; then
  echo ""
  echo "Cleaning up loopback aliases..."
  if [ -f "system_test/support/setup_test_network.sh" ]; then
    sudo bash system_test/support/setup_test_network.sh remove
    echo "✓ Loopback aliases removed"
  fi
fi

# Summary
echo ""
echo "======================="
echo "Test Summary"
echo "======================="
echo ""
echo "Individual Tests:"
TOTAL_PASSED=$((TOTAL_TESTS - TOTAL_FAILURES - TOTAL_SKIPPED))
echo "  Passed:  $TOTAL_PASSED"
echo "  Failed:  $TOTAL_FAILURES"
echo "  Skipped: $TOTAL_SKIPPED"
echo "  Total:   $TOTAL_TESTS"
echo ""
echo "Test Files:"
echo "  Passed:  ${#PASSED_TESTS[@]}"
echo "  Failed:  ${#FAILED_TESTS[@]}"
echo "  Total:   $((${#PASSED_TESTS[@]} + ${#FAILED_TESTS[@]}))"

if [ ${#FAILED_TESTS[@]} -gt 0 ]; then
  echo ""
  echo "Failed test files:"
  for test in "${FAILED_TESTS[@]}"; do
    echo "  - $test"
  done
  echo ""
  echo "Report saved to: $REPORT_FILE"
  [ "$NOTIFY" = true ] && [ -n "$NTFY_TOPIC" ] && curl -s -H "Title: System Tests Failed" -H "Priority: high" -d "$TOTAL_FAILURES failures in $TOTAL_TESTS tests (${#FAILED_TESTS[@]} files failed)" "https://ntfy.sh/$NTFY_TOPIC" >/dev/null 2>&1 || true
  exit 1
fi

echo ""
echo "All tests passed!"
echo ""
echo "Report saved to: $REPORT_FILE"
[ "$NOTIFY" = true ] && [ -n "$NTFY_TOPIC" ] && curl -s -H "Title: System Tests Passed" -d "$TOTAL_TESTS tests passed (${#PASSED_TESTS[@]} files)" "https://ntfy.sh/$NTFY_TOPIC" >/dev/null 2>&1 || true
exit 0
