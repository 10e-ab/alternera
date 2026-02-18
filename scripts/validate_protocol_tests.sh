#!/bin/bash
#
# Validate Protocol Test Suite
#
# This script validates that all protocol boundary tests are present
# and correctly structured. It does NOT run the tests (use run_system_test.sh for that).
#
# Usage:
#   ./scripts/validate_protocol_tests.sh
#

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SYSTEM_TEST_DIR="$PROJECT_DIR/system_test"

echo "============================================"
echo "Protocol Test Suite Validation"
echo "============================================"
echo ""

# Expected protocol test files
EXPECTED_TESTS=(
  # Phase 1: Critical Boundaries
  "body_conversion_chunked_to_http2_test.exs"
  "body_conversion_http2_to_chunked_test.exs"
  "connection_pool_protocol_isolation_test.exs"

  # Phase 2: Translation & Edge Cases
  "protocol_downgrade_graceful_test.exs"
  "protocol_upgrade_negotiation_test.exs"
  "http_method_translation_test.exs"
  "header_translation_http1_to_http2_test.exs"
  "header_translation_http2_to_http1_test.exs"
  "status_code_edge_cases_test.exs"
  "connection_close_protocol_mismatch_test.exs"
  "flow_control_interop_test.exs"
  "protocol_error_recovery_test.exs"

  # Phase 3: Advanced Scenarios
  "websocket_protocol_test.exs"
  "tls_alpn_advanced_test.exs"
  "connection_pool_advanced_test.exs"
  "trailer_headers_test.exs"
  "protocol_switching_stress_test.exs"
  "http2_settings_frames_test.exs"
  "h2c_cleartext_advanced_test.exs"
)

# Utility modules
UTILITY_MODULES=(
  "system_test/support/protocol_assertion.ex"
  "system_test/support/alpn_simulator.ex"
  "system_test/support/protocol_test_server.ex"
)

echo "Checking protocol test files..."
echo "-------------------------------"

MISSING_TESTS=()
FOUND_TESTS=()

for test_file in "${EXPECTED_TESTS[@]}"; do
  test_path="$SYSTEM_TEST_DIR/$test_file"
  if [ -f "$test_path" ]; then
    FOUND_TESTS+=("$test_file")
    echo "✓ $test_file"
  else
    MISSING_TESTS+=("$test_file")
    echo "✗ MISSING: $test_file"
  fi
done

echo ""
echo "Checking utility modules..."
echo "---------------------------"

MISSING_UTILS=()
FOUND_UTILS=()

for util_file in "${UTILITY_MODULES[@]}"; do
  util_path="$PROJECT_DIR/$util_file"
  if [ -f "$util_path" ]; then
    FOUND_UTILS+=("$util_file")
    echo "✓ $util_file"
  else
    MISSING_UTILS+=("$util_file")
    echo "✗ MISSING: $util_file"
  fi
done

echo ""
echo "Validating test file structure..."
echo "----------------------------------"

STRUCTURE_ERRORS=()

for test_file in "${FOUND_TESTS[@]}"; do
  test_path="$SYSTEM_TEST_DIR/$test_file"

  # Check for required components
  if ! grep -q "use ExUnit.Case" "$test_path"; then
    STRUCTURE_ERRORS+=("$test_file: Missing 'use ExUnit.Case'")
  fi

  if ! grep -q "@moduletag :system_test" "$test_path"; then
    STRUCTURE_ERRORS+=("$test_file: Missing '@moduletag :system_test'")
  fi

  if ! grep -q "ExUnit.run()" "$test_path"; then
    STRUCTURE_ERRORS+=("$test_file: Missing 'ExUnit.run()' at end")
  fi

  if ! grep -q "SystemTestHelper" "$test_path"; then
    STRUCTURE_ERRORS+=("$test_file: Not using SystemTestHelper")
  fi

  # Check for documentation
  if ! grep -q "@moduledoc" "$test_path"; then
    echo "⚠ Warning: $test_file missing @moduledoc"
  fi

  # Basic structure check passed
  if [ ${#STRUCTURE_ERRORS[@]} -eq 0 ]; then
    echo "✓ $test_file structure valid"
  fi
done

echo ""
echo "Checking CI configuration..."
echo "----------------------------"

CI_FILE="$PROJECT_DIR/.github/workflows/system-tests.yml"

if [ -f "$CI_FILE" ]; then
  echo "✓ CI workflow file exists: .github/workflows/system-tests.yml"

  # Check if protocol tests are referenced in CI
  if grep -q "body_conversion_chunked_to_http2_test.exs" "$CI_FILE"; then
    echo "✓ Protocol tests configured in CI"
  else
    echo "⚠ Warning: Protocol tests may not be configured in CI"
  fi
else
  echo "✗ MISSING: CI workflow file"
fi

echo ""
echo "Checking documentation..."
echo "-------------------------"

DOC_FILE="$PROJECT_DIR/docs/PROTOCOL_TESTING_GUIDE.md"

if [ -f "$DOC_FILE" ]; then
  echo "✓ Protocol testing guide exists: docs/PROTOCOL_TESTING_GUIDE.md"

  # Check documentation completeness
  DOC_WORD_COUNT=$(wc -w < "$DOC_FILE")
  if [ "$DOC_WORD_COUNT" -gt 1000 ]; then
    echo "✓ Documentation is comprehensive ($DOC_WORD_COUNT words)"
  else
    echo "⚠ Warning: Documentation may be incomplete ($DOC_WORD_COUNT words)"
  fi
else
  echo "✗ MISSING: Protocol testing guide"
fi

echo ""
echo "============================================"
echo "Validation Summary"
echo "============================================"
echo ""

TOTAL_TESTS=${#EXPECTED_TESTS[@]}
FOUND_COUNT=${#FOUND_TESTS[@]}
MISSING_COUNT=${#MISSING_TESTS[@]}

echo "Protocol Tests:"
echo "  Found:   $FOUND_COUNT / $TOTAL_TESTS"
echo "  Missing: $MISSING_COUNT"
echo ""

echo "Utility Modules:"
echo "  Found:   ${#FOUND_UTILS[@]} / ${#UTILITY_MODULES[@]}"
echo "  Missing: ${#MISSING_UTILS[@]}"
echo ""

if [ ${#STRUCTURE_ERRORS[@]} -gt 0 ]; then
  echo "Structure Errors:"
  for error in "${STRUCTURE_ERRORS[@]}"; do
    echo "  - $error"
  done
  echo ""
fi

# Calculate coverage percentage
COVERAGE_PERCENT=$((FOUND_COUNT * 100 / TOTAL_TESTS))

echo "Test Coverage: $COVERAGE_PERCENT%"
echo ""

# Final result
if [ $MISSING_COUNT -eq 0 ] && [ ${#MISSING_UTILS[@]} -eq 0 ] && [ ${#STRUCTURE_ERRORS[@]} -eq 0 ]; then
  echo "✅ VALIDATION PASSED"
  echo ""
  echo "All protocol tests and utilities are present and correctly structured."
  echo ""
  echo "To run the protocol test suite:"
  echo "  1. Start the proxy server: iex -S mix phx.server"
  echo "  2. Run tests: ./system_test/run_system_test.sh"
  echo ""
  exit 0
else
  echo "❌ VALIDATION FAILED"
  echo ""

  if [ $MISSING_COUNT -gt 0 ]; then
    echo "Missing test files:"
    for test in "${MISSING_TESTS[@]}"; do
      echo "  - $test"
    done
    echo ""
  fi

  if [ ${#MISSING_UTILS[@]} -gt 0 ]; then
    echo "Missing utility modules:"
    for util in "${MISSING_UTILS[@]}"; do
      echo "  - $util"
    done
    echo ""
  fi

  echo "Please create the missing files and fix structure errors."
  echo ""
  exit 1
fi
