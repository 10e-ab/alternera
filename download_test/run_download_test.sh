#!/bin/bash
# =============================================================================
# Download Test Runner
# =============================================================================
#
# Verifies proxy correctness by downloading JRuby Maven dependencies both
# directly and through the proxy, then SHA-256 comparing all files.
#
# Usage:
#   ./download_test/run_download_test.sh
#   ./download_test/run_download_test.sh --protocol http1
#   ./download_test/run_download_test.sh --protocol http2 --proxy-port 8888
#   ./download_test/run_download_test.sh --help
#
# Prerequisites:
#   - mvn on PATH
#   - Proxy running on port 8888 (or specified port)
#   - Phoenix server running on port 4000 (or specified port)
#   - Load Test tenant configured (see load_test/setup_load_test.sh)
#   - .load_test_api_key file in project root (or --api-key flag)
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
MAVEN_DIR="$SCRIPT_DIR/maven"
TMP_DIR="$SCRIPT_DIR/tmp"
REPORTS_DIR="$SCRIPT_DIR/reports"

mkdir -p "$TMP_DIR" "$REPORTS_DIR"

# Defaults
PROXY_HOST="${PROXY_HOST:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-8888}"
PROTOCOL="${PROTOCOL:-both}"
PHOENIX_PORT="${PHOENIX_PORT:-4000}"
PHOENIX_HOST="${PHOENIX_HOST:-127.0.0.1}"
# Guard: set to true once run_protocol first modifies tenant settings
TENANT_TOUCHED=false
# Use DOWNLOAD_TEST_TENANT_ID (the tenant that 127.0.0.1 maps to in proxy_ip_addresses)
# NOT LOAD_TEST_TENANT_ID - Maven connects from 127.0.0.1, not 127.0.0.4
TENANT_ID="${DOWNLOAD_TEST_TENANT_ID:-}"
API_KEY="${TEST_API_KEY:-}"

# Portable millisecond timestamp. GNU date supports %N; macOS/BSD date does
# NOT — and it does not error, it emits a literal "N" (e.g. "17801422023N"),
# which then breaks arithmetic. So detect non-numeric output and fall back to
# perl rather than relying on date's exit status.
timestamp_ms() {
  local t
  t=$(date +%s%3N 2>/dev/null)
  case "$t" in
    '' | *[!0-9]*) perl -MTime::HiRes=time -e 'printf "%d\n", time()*1000' ;;
    *) printf '%s\n' "$t" ;;
  esac
}

show_usage() {
  echo "Usage: $0 [options]"
  echo ""
  echo "Options:"
  echo "  --proxy-host HOST      Proxy host (default: 127.0.0.1)"
  echo "  --proxy-port PORT      Proxy port (default: 8888)"
  echo "  --protocol PROTO       Protocol: http1|http2|both (default: both)"
  echo "  --tenant-id ID         UUID of the tenant that 127.0.0.1 maps to in proxy_ip_addresses"
  echo "                         (or set DOWNLOAD_TEST_TENANT_ID env var)"
  echo "                         Note: NOT the Load Test tenant - Maven connects from 127.0.0.1"
  echo "  --api-key KEY          API key (or reads .download_test_api_key file, falls back to .load_test_api_key)"
  echo "  --phoenix-host HOST    Phoenix server host (default: 127.0.0.1)"
  echo "  --phoenix-port PORT    Phoenix server port (default: 4000)"
  echo "  -h, --help             Show this help"
  echo ""
  echo "Examples:"
  echo "  $0                          # Run both protocols"
  echo "  $0 --protocol http1         # HTTP/1.1 only"
  echo "  $0 --protocol http2         # HTTP/2 only"
  echo "  $0 --proxy-port 9999        # Custom proxy port"
}

# Parse arguments
while [[ $# -gt 0 ]]; do
  case $1 in
    --proxy-host)
      PROXY_HOST="$2"
      shift 2
      ;;
    --proxy-port)
      PROXY_PORT="$2"
      shift 2
      ;;
    --protocol)
      PROTOCOL="$2"
      shift 2
      ;;
    --tenant-id)
      TENANT_ID="$2"
      shift 2
      ;;
    --api-key)
      API_KEY="$2"
      shift 2
      ;;
    --phoenix-host)
      PHOENIX_HOST="$2"
      shift 2
      ;;
    --phoenix-port)
      PHOENIX_PORT="$2"
      shift 2
      ;;
    -h|--help)
      show_usage
      exit 0
      ;;
    *)
      echo "Error: Unknown option '$1'"
      echo ""
      show_usage
      exit 1
      ;;
  esac
done

# Load API key from file if not set
if [ -z "$API_KEY" ] && [ -f "$PROJECT_DIR/.download_test_api_key" ]; then
  API_KEY="$(tr -d '[:space:]' < "$PROJECT_DIR/.download_test_api_key")"
elif [ -z "$API_KEY" ] && [ -f "$PROJECT_DIR/.load_test_api_key" ]; then
  API_KEY="$(tr -d '[:space:]' < "$PROJECT_DIR/.load_test_api_key")"
fi

API_BASE_URL="http://${PHOENIX_HOST}:${PHOENIX_PORT}"

# Validate inputs
if ! command -v mvn &>/dev/null; then
  echo "ERROR: 'mvn' not found on PATH. Please install Maven."
  exit 1
fi

if [ -z "$API_KEY" ]; then
  echo "ERROR: API key not set. Use --api-key or create .download_test_api_key in project root."
  exit 1
fi

if [ -z "$TENANT_ID" ]; then
  echo "ERROR: Tenant ID not set. Use --tenant-id or set DOWNLOAD_TEST_TENANT_ID env var."
  echo "       This must be the tenant that 127.0.0.1 maps to in proxy_ip_addresses."
  echo "       Query: SELECT tenant_id FROM proxy_ip_addresses WHERE ip_address = '127.0.0.1'"
  exit 1
fi

case "$PROTOCOL" in
  http1|http2|both) ;;
  *)
    echo "ERROR: Invalid protocol '$PROTOCOL'. Must be http1, http2, or both."
    exit 1
    ;;
esac

if [[ ! "$PROXY_PORT" =~ ^[0-9]+$ ]]; then
  echo "ERROR: Invalid proxy port '$PROXY_PORT'. Must be a positive integer."
  exit 1
fi


trap restore_tenant EXIT

# Validate proxy reachable
if ! nc -z "$PROXY_HOST" "$PROXY_PORT" 2>/dev/null; then
  echo "WARNING: Proxy at ${PROXY_HOST}:${PROXY_PORT} does not appear to be reachable."
  echo "         Make sure the proxy server is running before continuing."
fi

# =============================================================================
# Tenant management
# =============================================================================

api_call() {
  local method="$1"
  local endpoint="$2"
  local data="$3"

  if [ -n "$data" ]; then
    curl -s -X "$method" \
      -H "Authorization: Bearer $API_KEY" \
      -H "Content-Type: application/json" \
      -d "$data" \
      "${API_BASE_URL}${endpoint}"
  else
    curl -s -X "$method" \
      -H "Authorization: Bearer $API_KEY" \
      "${API_BASE_URL}${endpoint}"
  fi
}

restore_tenant() {
  # Only restore if we actually modified the tenant during this run.
  [ "$TENANT_TOUCHED" = "true" ] || return 0
  echo ""
  echo "Restoring tenant settings..."
  result=$(api_call POST "/api/test/tenants/${TENANT_ID}/reset" "" || true)
  if echo "$result" | grep -q '"success":true'; then
    echo "✓ Tenant settings restored"
  else
    echo "✗ Failed to restore tenant: $result"
  fi
}

# =============================================================================
# Run downloads for a single protocol
# =============================================================================

run_protocol() {
  local proto="$1"  # http1 or http2

  echo ""
  echo "=========================================="
  echo "  Download Test: ${proto}"
  echo "=========================================="

  local direct_dir="$TMP_DIR/direct-${proto}"
  local proxy_dir="$TMP_DIR/proxy-${proto}"
  local timing_file="$TMP_DIR/timing-${proto}.json"
  local settings_direct="$TMP_DIR/settings-direct-${proto}.xml"
  local settings_proxy="$TMP_DIR/settings-proxy-${proto}.xml"

  # Clear and recreate directories
  rm -rf "$direct_dir" "$proxy_dir"
  mkdir -p "$direct_dir" "$proxy_dir"

  # Generate settings files with substituted paths
  sed \
    -e "s#__REPO_PATH__#${direct_dir}#g" \
    "$MAVEN_DIR/settings-direct.xml" > "$settings_direct"

  sed \
    -e "s#__REPO_PATH__#${proxy_dir}#g" \
    -e "s#__PROXY_HOST__#${PROXY_HOST}#g" \
    -e "s#__PROXY_PORT__#${PROXY_PORT}#g" \
    "$MAVEN_DIR/settings-proxy.xml" > "$settings_proxy"

  # Configure tenant for this protocol.
  # Maven Central is HTTPS-only, so the H1 case must use `https` (HTTP/1.1
  # over TLS → allowed_inbound/outbound = [https1]). The old `http` value
  # mapped to cleartext-only [:http1], which the proxy correctly refuses for
  # the TLS inbound — recording 0 exchanges and failing the run. `https`
  # exercises the genuine H1→H1 path against the HTTPS upstream.
  local mvn_protocol
  if [ "$proto" = "http1" ]; then
    mvn_protocol="https"
  else
    mvn_protocol="http2"
  fi

  echo ""
  echo "Resetting tenant settings..."
  TENANT_TOUCHED=true
  result=$(api_call POST "/api/test/tenants/${TENANT_ID}/reset" "")
  if echo "$result" | grep -q '"success":true'; then
    echo "✓ Tenant reset"
  else
    echo "✗ Failed to reset tenant: $result"
    return 1
  fi

  echo "Configuring tenant for ${proto}..."
  result=$(api_call POST "/api/test/tenants/${TENANT_ID}/configure" "{\"protocol\":\"${mvn_protocol}\"}")
  if echo "$result" | grep -q '"success":true'; then
    echo "✓ Tenant configured for ${mvn_protocol}"
  else
    echo "✗ Failed to configure tenant: $result"
    return 1
  fi

  # --- Direct download ---
  echo ""
  echo "Running DIRECT download (${proto})..."
  direct_start=$(timestamp_ms)
  # Unset JAVA_TOOL_OPTIONS so JVM proxy settings don't interfere with direct download
  env -u JAVA_TOOL_OPTIONS mvn dependency:resolve \
    -s "$settings_direct" \
    -f "$MAVEN_DIR/pom.xml" \
    -Dmaven.repo.local="$direct_dir" \
    -Dhttp.proxyHost="" -Dhttps.proxyHost="" \
    --quiet
  direct_end=$(timestamp_ms)
  echo "✓ Direct download complete ($(( direct_end - direct_start ))ms)"

  # --- Proxy download ---
  echo ""
  echo "Running PROXY download (${proto})..."
  proxy_start=$(timestamp_ms)
  # Unset JAVA_TOOL_OPTIONS (same as the direct run above): a shell-global
  # JAVA_TOOL_OPTIONS — e.g. Anypoint/Azure dev setups exporting
  # -Dhttps.proxyHost/proxyPort=8888 + nonProxyHosts=localhost — otherwise
  # overrides settings-proxy.xml and points mvn at the wrong proxy, so the
  # proxy download fetches nothing and every file shows up "missing".
  env -u JAVA_TOOL_OPTIONS mvn dependency:resolve \
    -s "$settings_proxy" \
    -f "$MAVEN_DIR/pom.xml" \
    -Dmaven.repo.local="$proxy_dir" \
    --quiet
  proxy_end=$(timestamp_ms)
  echo "✓ Proxy download complete ($(( proxy_end - proxy_start ))ms)"

  # Write timing JSON
  cat > "$timing_file" <<EOF
{"direct_start": ${direct_start}, "direct_end": ${direct_end}, "proxy_start": ${proxy_start}, "proxy_end": ${proxy_end}}
EOF

  # Verify
  echo ""
  echo "Verifying downloads (${proto})..."
  if (cd "$PROJECT_DIR" && elixir download_test/verify_downloads.exs \
      --protocol "$proto" \
      --proxy-host "$PROXY_HOST" \
      --proxy-port "$PROXY_PORT"); then
    echo "PASSED: ${proto}"
    return 0
  else
    echo "FAILED: ${proto}"
    return 1
  fi
}

# =============================================================================
# Main
# =============================================================================

echo "=========================================="
echo "  ReactiveProxy Download Test Suite"
echo "=========================================="
echo ""
echo "  Proxy:    ${PROXY_HOST}:${PROXY_PORT}"
echo "  Phoenix:  ${PHOENIX_HOST}:${PHOENIX_PORT}"
echo "  Protocol: ${PROTOCOL}"
echo "  Tenant:   ${TENANT_ID}"
echo ""

OVERALL_PASS=true

if [ "$PROTOCOL" = "http1" ] || [ "$PROTOCOL" = "both" ]; then
  if ! run_protocol "http1"; then
    OVERALL_PASS=false
  fi
fi

if [ "$PROTOCOL" = "http2" ] || [ "$PROTOCOL" = "both" ]; then
  if ! run_protocol "http2"; then
    OVERALL_PASS=false
  fi
fi

echo ""
echo "=========================================="
if [ "$OVERALL_PASS" = true ]; then
  echo "  OVERALL: PASSED"
  exit 0
else
  echo "  OVERALL: FAILED"
  exit 1
fi
