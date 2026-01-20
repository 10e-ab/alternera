#!/bin/bash
#
# Run system tests for ReactiveProxy
#
# Usage:
#   ./system_tests/run_system_tests.sh [options] [test_files...]
#
# Options:
#   --setup-network    Setup loopback aliases before running tests
#   --cleanup-network  Cleanup loopback aliases after running tests
#   --all              Run all system tests
#   --skip-loopback    Skip tests requiring loopback aliases
#   --help             Show this help message
#
# Examples:
#   ./system_tests/run_system_tests.sh                              # Run all tests
#   ./system_tests/run_system_tests.sh --setup-network              # Setup network and run tests
#   ./system_tests/run_system_tests.sh system_tests/proxy_auth_test.exs  # Run specific test file
#

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPORTS_DIR="$SCRIPT_DIR/reports"

# Ensure reports directory exists
mkdir -p "$REPORTS_DIR"

SETUP_NETWORK=false
CLEANUP_NETWORK=false
SKIP_LOOPBACK=false
RUN_ALL=false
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
if ! nc -z 127.0.0.1 8888 2>/dev/null; then
  echo "Error: Proxy server not running on port 8888"
  echo ""
  echo "Please start the server first:"
  echo "  iex -S mix phx.server"
  echo ""
  exit 1
fi
echo "✓ Proxy server is running on port 8888"

# Check if Phoenix is running
if nc -z 127.0.0.1 4000 2>/dev/null; then
  echo "✓ Phoenix server is running on port 4000"
else
  echo "⚠ Phoenix server not detected on port 4000 (may not be needed for all tests)"
fi

# Setup loopback aliases if requested
if [ "$SETUP_NETWORK" = true ]; then
  echo ""
  echo "Setting up loopback aliases..."
  if [ -f "system_tests/support/setup_test_network.sh" ]; then
    sudo bash system_tests/support/setup_test_network.sh
    echo "✓ Loopback aliases configured"
  else
    echo "⚠ Network setup script not found at system_tests/support/setup_test_network.sh"
  fi
fi

# Build test file list
if [ "$RUN_ALL" = true ] || [ ${#TEST_FILES[@]} -eq 0 ]; then
  # Default: run all test files
  TEST_FILES=(
    "system_tests/http_exchange_recording_test.exs"
    "system_tests/data_protection_test.exs"
    "system_tests/proxy_auth_test.exs"
    "system_tests/multitenancy_test.exs"
    "system_tests/routing_rules_test.exs"
    "system_tests/routing_transformations_test.exs"
    "system_tests/routing_engine_test.exs"
    "system_tests/testing_test.exs"
    "system_tests/passthrough_stats_test.exs"
    "system_tests/websocket_proxy_test.exs"
    "system_tests/ssl_certificate_test.exs"
    "system_tests/ssl_mitm_test.exs"
    "system_tests/http1_inbound_test.exs"
    "system_tests/http1_outbound_test.exs"
    "system_tests/http2_inbound_test.exs"
    "system_tests/http2_outbound_test.exs"
    "system_tests/large_payload_test.exs"
    "system_tests/passthrough_mode_test.exs"
    "system_tests/error_handling_test.exs"
    "system_tests/error_handling_advanced_test.exs"
    "system_tests/connection_pool_test.exs"
    "system_tests/connection_pool_advanced_test.exs"
    "system_tests/routing_transformations_advanced_test.exs"
    "system_tests/connection_handling_advanced_test.exs"
  )
fi

# Generate report filename with timestamp
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
REPORT_FILE="$REPORTS_DIR/system_tests_${TIMESTAMP}.log"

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

  # Run the test file
  # We use MIX_ENV=dev since system tests run against the dev database
  # Use `mix run --no-start` to load code without starting the app (proxy already running)
  MIX_ENV=dev mix run --no-start "$test_file" $EXCLUDE_TAGS
  TEST_EXIT_CODE=$?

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
  if [ -f "system_tests/support/setup_test_network.sh" ]; then
    sudo bash system_tests/support/setup_test_network.sh remove
    echo "✓ Loopback aliases removed"
  fi
fi

# Summary
echo ""
echo "======================="
echo "Test Summary"
echo "======================="
echo "Passed: ${#PASSED_TESTS[@]}"
echo "Failed: ${#FAILED_TESTS[@]}"

if [ ${#FAILED_TESTS[@]} -gt 0 ]; then
  echo ""
  echo "Failed tests:"
  for test in "${FAILED_TESTS[@]}"; do
    echo "  - $test"
  done
  echo ""
  echo "Report saved to: $REPORT_FILE"
  exit 1
fi

echo ""
echo "All tests passed!"
echo ""
echo "Report saved to: $REPORT_FILE"
exit 0
