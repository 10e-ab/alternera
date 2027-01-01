#!/bin/bash
#
# Run system tests for Alternera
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
#   --door D           Pipeline matrix files: forward | reverse | both (default both)
#   --mode M           Pipeline matrix files: interpreted | compiled | both (default both)
#   --quick            Exclude :large_body cases (bodies over 16 MiB)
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
QUICK=false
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
    --door)
      export PIPELINE_DOORS="$2"
      shift 2
      ;;
    --mode)
      export PIPELINE_MODES="$2"
      shift 2
      ;;
    --quick)
      QUICK=true
      shift
      ;;
    --help)
      head -n 23 "$0" | tail -n 21
      exit 0
      ;;
    *)
      TEST_FILES+=("$1")
      shift
      ;;
  esac
done

cd "$PROJECT_DIR"

echo "Pipeline matrix: doors=${PIPELINE_DOORS:-both} modes=${PIPELINE_MODES:-both}$([ "$QUICK" = true ] && echo ' (quick: no :large_body)')"

# Portable TCP connectivity check: nc if available, otherwise bash /dev/tcp with timeout.
check_port() {
  local host=$1 port=$2
  if command -v nc &>/dev/null; then
    nc -z -w 3 "$host" "$port" 2>/dev/null
  else
    timeout 3 bash -c "echo > /dev/tcp/$1/$2" 2>/dev/null
  fi
}

# If --setup-network was passed alone (no test files, no --all), just set up and exit
if [ "$SETUP_NETWORK" = true ] && [ ${#TEST_FILES[@]} -eq 0 ] && [ "$RUN_ALL" = false ]; then
  echo "Setting up loopback aliases..."
  if [ -f "system_test/support/setup_test_network.sh" ]; then
    sudo bash system_test/support/setup_test_network.sh
    echo "✓ Loopback aliases configured"
  else
    echo "ERROR: Network setup script not found at system_test/support/setup_test_network.sh"
    exit 1
  fi
  exit 0
fi

# Check if proxy is running
echo "Checking proxy server status..."
if ! check_port "$PROXY_HOST" "$PROXY_PORT"; then
  echo "Error: Proxy server not running on ${PROXY_HOST}:${PROXY_PORT}"
  echo ""
  echo "Please start the server first:"
  echo "  iex -S mix phx.server"
  echo ""
  exit 1
fi
echo "✓ Proxy server is running on ${PROXY_HOST}:${PROXY_PORT}"

# Check if Phoenix is running
if check_port "$PHOENIX_HOST" "$PHOENIX_PORT"; then
  echo "✓ Phoenix server is running on ${PHOENIX_HOST}:${PHOENIX_PORT}"

  # Check if test mode is enabled (required for compiled pipelines, rate limiting, and other test endpoints)
  # Without auth, test endpoints return 403 (test mode off) or 401 (test mode on, auth needed)
  TEST_MODE_STATUS=$(curl -s -o /dev/null -w "%{http_code}" "${API_BASE_URL:-http://${PHOENIX_HOST}:${PHOENIX_PORT}}/api/test/exchanges" 2>/dev/null || echo "000")
  if [ "$TEST_MODE_STATUS" = "403" ]; then
    echo "⚠ TEST_MODE_ENABLED is not set — tests requiring test API endpoints will fail (compiled pipelines, rate limiting, etc.)"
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

# A misspelled name stops the run: skipping it ended in "All tests passed!"
# and exit code 0 with nothing run.
MISSING_FILE=false
for file in "${TEST_FILES[@]}"; do
  if [ ! -f "$file" ]; then
    echo "Error: no such test file: $file"
    MISSING_FILE=true
  fi
done
if [ "$MISSING_FILE" = true ]; then
  exit 1
fi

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
TOTAL_PASSED=0
TOTAL_FAILURES=0
TOTAL_SKIPPED=0

# Temp dir for per-file results (used to build JSON report)
JSON_TMPDIR=$(mktemp -d)
JSON_FILE_INDEX=0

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
    EXCLUDE_TAGS="--exclude requires_loopback_aliases --exclude requires_loopback_alias_127_0_0_99"
  fi
  if [ "$QUICK" = true ]; then
    EXCLUDE_TAGS="$EXCLUDE_TAGS --exclude large_body"
  fi

  # Credential-less identity modes: basic-auth (027, FR-051/053) and none
  # (the front-end authenticates for us, e.g. the companion tunnel's client
  # cert). No loopback aliases exist or are needed; tests whose SUBJECT is
  # source-IP auth are excluded, as are h2c tests (h2c prior-knowledge has
  # no credential path on the wire).
  if [ "$TEST_AUTH_MODE" = "basic" ] || [ "$TEST_AUTH_MODE" = "none" ]; then
    EXCLUDE_TAGS="$EXCLUDE_TAGS --exclude requires_ip_auth --exclude requires_loopback_aliases --exclude requires_loopback_alias_127_0_0_99"
  fi

  # Run the test file and capture output to parse test counts
  # We use MIX_ENV=dev since system tests run against the dev database
  # Use `mix run --no-start` to load code without starting the app (proxy already running).
  # --no-deps-check: the release runner bundle (027) is pre-built and has no
  # git binary — the lock check would shell out to git for git-sourced deps
  # (test_server, heroicons) and crash; in dev it just skips a redundant check.
  TEST_OUTPUT=$(MIX_ENV=dev mix run --no-deps-check --no-start "$test_file" $EXCLUDE_TAGS 2>&1)
  TEST_EXIT_CODE=$?

  # Print the output
  echo "$TEST_OUTPUT"

  # Parse the ExUnit summary. Elixir >= 1.20 prints a "Result:" line:
  #   Result: 11 passed[, 1 invalid][, 1 skipped][, 3 excluded]     all passed
  #   Result: 140/175 passed[, ...]                                 some failed
  #   Result: 0 tests[, 10 excluded]                                nothing ran
  # optionally with a "(53/54 doctests, …)" breakdown after "passed" and a
  # separate "Failed: …" line. Elixir < 1.20 printed "175 tests, 35 failures"
  # instead — BOTH are accepted, so this script keeps working either side of an
  # Elixir upgrade. (Matching only the pre-1.20 wording is what made a whole
  # 170-file run report 0 passed / 170 failed: every file fell through to the
  # "never ran" branch below while its tests had in fact passed.)
  FILE_TESTS=0
  FILE_FAILURES=0
  FILE_SKIPPED=0
  FILE_NO_SUMMARY=false
  # Elixir 1.20's counts leave skipped and invalid tests out ("Result: 1
  # passed, 1 skipped", "Result: 0 tests, 5 invalid"); the pre-1.20 "N tests"
  # count holds them. Both are added to a 1.20 count below, so that
  # passed = total - failures - skipped holds for both.
  FILE_COUNT_HAS_ALL=false

  # Last summary-shaped line wins: test files print their own "Result: …"
  # progress lines, and ExUnit's summary is the final one.
  SUMMARY_LINE=$(printf '%s\n' "$TEST_OUTPUT" \
    | grep -aE 'Result: [0-9]+(/[0-9]+)? (passed|tests)' | tail -1)

  if [[ "$SUMMARY_LINE" =~ Result:\ ([0-9]+)/([0-9]+)\ passed ]]; then
    FILE_PASSED="${BASH_REMATCH[1]}"
    FILE_TESTS="${BASH_REMATCH[2]}"
    FILE_FAILURES=$((FILE_TESTS - FILE_PASSED))
  elif [[ "$SUMMARY_LINE" =~ Result:\ ([0-9]+)\ passed ]]; then
    FILE_TESTS="${BASH_REMATCH[1]}"
  elif [[ "$SUMMARY_LINE" =~ Result:\ ([0-9]+)\ tests ]]; then
    FILE_TESTS="${BASH_REMATCH[1]}"
  elif [[ "$TEST_OUTPUT" =~ ([0-9]+)\ tests?,\ ([0-9]+)\ failures? ]]; then
    FILE_TESTS="${BASH_REMATCH[1]}"
    FILE_FAILURES="${BASH_REMATCH[2]}"
    FILE_COUNT_HAS_ALL=true
    # Pre-1.20 counts sit in the summary block, not on one line.
    SUMMARY_LINE="$TEST_OUTPUT"
  else
    # No ExUnit summary at all: the file loaded and exited 0 without ever
    # running its tests — almost always a missing trailing runner:
    #   %{failures: failures} = ExUnit.run()
    #   System.halt(min(failures, 1))
    # Reporting that as a pass reports green for tests that never executed, so
    # it is a hard failure of the file. Counted as one synthetic test+failure so
    # the summary arithmetic (passed = total - failures - skipped) stays sane.
    FILE_NO_SUMMARY=true
    FILE_TESTS=1
    FILE_FAILURES=1
    echo ""
    echo "✗ No ExUnit summary in output — this file never ran its tests."
    echo "  It must end with: %{failures: failures} = ExUnit.run(); System.halt(min(failures, 1))"
  fi

  if [ "$FILE_NO_SUMMARY" = false ]; then
    if [[ "$SUMMARY_LINE" =~ ([0-9]+)\ skipped ]]; then
      FILE_SKIPPED="${BASH_REMATCH[1]}"
      if [ "$FILE_COUNT_HAS_ALL" = false ]; then
        FILE_TESTS=$((FILE_TESTS + FILE_SKIPPED))
      fi
    fi

    # Invalid tests (setup_all failures) count as failures for reporting.
    if [[ "$SUMMARY_LINE" =~ ([0-9]+)\ invalid ]]; then
      FILE_INVALID="${BASH_REMATCH[1]}"
      FILE_FAILURES=$((FILE_FAILURES + FILE_INVALID))
      if [ "$FILE_COUNT_HAS_ALL" = false ]; then
        FILE_TESTS=$((FILE_TESTS + FILE_INVALID))
      fi
    fi
  fi

  TOTAL_TESTS=$((TOTAL_TESTS + FILE_TESTS))
  TOTAL_FAILURES=$((TOTAL_FAILURES + FILE_FAILURES))
  TOTAL_SKIPPED=$((TOTAL_SKIPPED + FILE_SKIPPED))

  # Parse duration from ExUnit output (e.g., "Finished in 1.3 seconds")
  FILE_DURATION_MS=0
  if [[ "$TEST_OUTPUT" =~ Finished\ in\ ([0-9]+\.[0-9]+)\ seconds ]]; then
    # Convert seconds to milliseconds using awk (bash can't do float math)
    FILE_DURATION_MS=$(awk "BEGIN {printf \"%d\", ${BASH_REMATCH[1]} * 1000}")
  fi

  if [ $TEST_EXIT_CODE -eq 0 ] && [ $FILE_FAILURES -eq 0 ]; then
    PASSED_TESTS+=("$test_file")
    echo "✓ PASSED: $test_file"
    FILE_STATUS="pass"
  elif [ "$FILE_NO_SUMMARY" = true ]; then
    FAILED_TESTS+=("$test_file")
    echo "✗ FAILED (no tests ran): $test_file"
    FILE_STATUS="fail"
  else
    FAILED_TESTS+=("$test_file")
    echo "✗ FAILED: $test_file"
    FILE_STATUS="fail"
  fi

  # Save per-file result to temp dir for JSON assembly
  # For failed files, save raw output so TestWorker can extract failure details
  printf '%s\n' "$FILE_STATUS" > "$JSON_TMPDIR/${JSON_FILE_INDEX}_status"
  printf '%s\n' "$test_file" > "$JSON_TMPDIR/${JSON_FILE_INDEX}_file"
  printf '%s\n' "$FILE_TESTS" > "$JSON_TMPDIR/${JSON_FILE_INDEX}_tests"
  printf '%s\n' "$FILE_FAILURES" > "$JSON_TMPDIR/${JSON_FILE_INDEX}_failures"
  printf '%s\n' "$FILE_SKIPPED" > "$JSON_TMPDIR/${JSON_FILE_INDEX}_skipped"
  printf '%s\n' "$FILE_DURATION_MS" > "$JSON_TMPDIR/${JSON_FILE_INDEX}_duration_ms"
  if [ "$FILE_STATUS" = "fail" ]; then
    printf '%s' "$TEST_OUTPUT" > "$JSON_TMPDIR/${JSON_FILE_INDEX}_output"
  fi
  JSON_FILE_INDEX=$((JSON_FILE_INDEX + 1))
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

# Write JSON results file using Elixir (handles escaping reliably, no jq dependency)
JSON_REPORT_FILE="${REPORT_FILE%.log}.json"
OVERALL_STATUS="pass"
[ ${#FAILED_TESTS[@]} -gt 0 ] && OVERALL_STATUS="fail"

# Write a temp Elixir script to assemble JSON from per-file temp files
# NOTE: Uses Elixir 1.18+ stdlib JSON module (no Mix deps needed)
JSON_SCRIPT="$JSON_TMPDIR/_build_json.exs"
cat > "$JSON_SCRIPT" << 'ELIXIR_EOF'
[tmpdir, count_str, output_path, total_s, passed_s, failed_s, skipped_s, status] = System.argv()
count = String.to_integer(count_str)

file_results =
  if count == 0 do
    []
  else
    Enum.map(0..(count - 1), fn i ->
      read = fn name -> File.read!(Path.join(tmpdir, "#{i}_#{name}")) |> String.trim() end
      result = %{
        file: read.("file"),
        status: read.("status"),
        tests: String.to_integer(read.("tests")),
        failures: String.to_integer(read.("failures")),
        skipped: String.to_integer(read.("skipped")),
        duration_ms: String.to_integer(read.("duration_ms"))
      }
      output_file = Path.join(tmpdir, "#{i}_output")
      if File.exists?(output_file), do: Map.put(result, :output, File.read!(output_file)), else: result
    end)
  end

data = %{
  status: status,
  timestamp: DateTime.to_iso8601(DateTime.utc_now()),
  total: String.to_integer(total_s),
  passed: String.to_integer(passed_s),
  failed: String.to_integer(failed_s),
  skipped: String.to_integer(skipped_s),
  file_results: file_results
}

File.write!(output_path, JSON.encode!(data))
ELIXIR_EOF

elixir "$JSON_SCRIPT" "$JSON_TMPDIR" "$JSON_FILE_INDEX" "$JSON_REPORT_FILE" \
  "$TOTAL_TESTS" "$TOTAL_PASSED" "$TOTAL_FAILURES" "$TOTAL_SKIPPED" "$OVERALL_STATUS"

# Clean up temp dir
rm -rf "$JSON_TMPDIR"

if [ -s "$JSON_REPORT_FILE" ]; then
  echo "JSON results saved to: $JSON_REPORT_FILE"
else
  echo "Warning: failed to write JSON results"
fi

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
