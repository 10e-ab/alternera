#!/bin/bash
# =============================================================================
# Download Test Runner (Maven large-file verification)
# =============================================================================
#
# Resolves a large, real Maven dependency tree (JRuby) twice — once straight
# from Maven Central, once through the proxy — and SHA-256 compares every
# artifact. A perfect match is evidence the proxy forwarded every byte of a
# large transfer faithfully; a mismatch names the artifact.
#
# Usage:
#   ./download_test/run_download_test.sh
#   ./download_test/run_download_test.sh --protocol http1
#   ./download_test/run_download_test.sh --protocol http2 --proxy-port 8888
#   ./download_test/run_download_test.sh --help
#
# Options:
#   --proxy-host HOST      Proxy host (default: 127.0.0.1)
#   --proxy-port PORT      Proxy port (default: 8888)
#   --protocol PROTO       http1 (HTTP/1.1 over TLS) | http2 | both (default: both)
#   --tenant-id ID         Tenant the run is attributed to
#                          (or LOAD_TEST_TENANT_ID; the Load Test tenant)
#   --api-key KEY          Load API key (or TEST_API_KEY, or
#                          .download_test_api_key / .load_test_api_key)
#   --phoenix-host HOST    Phoenix server host (default: 127.0.0.1)
#   --phoenix-port PORT    Phoenix server port (default: 4000)
#   -h, --help             Show this help
#
# Identity: the run MINTS its own basic-auth proxy credential against the
# tenant (POST /api/test/tenants/:id/test-identities) and hands it to Maven in
# the generated settings file. It does NOT authenticate by source IP: Maven
# cannot bind a source address, and Maven runs in a container whose source
# address is a bridge address.
#
# Maven runs in a docker sidecar (maven:3-eclipse-temurin-21 by default,
# MAVEN_IMAGE overrides) — this deployment ships no JDK.
#
# Output: streams progress, writes
# download_test/reports/download_<protocol>_<ts>.json, and ends with the
# `LOAD_TEST_EXIT_CODE:<n>` sentinel the Observatory worker watches for.
#
# Exit codes: 0 = every compared artifact matched, 1 = some differed,
# 2 = a prerequisite is missing, 3 = the comparison could not be performed.
# =============================================================================

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPORTS_DIR="$SCRIPT_DIR/reports"
mkdir -p "$REPORTS_DIR" "$SCRIPT_DIR/tmp"

PROXY_HOST="${PROXY_HOST:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-8888}"
PHOENIX_HOST="${PHOENIX_HOST:-127.0.0.1}"
PHOENIX_PORT="${PHOENIX_PORT:-4000}"
PROTOCOL="${PROTOCOL:-both}"
TENANT_ID="${LOAD_TEST_TENANT_ID:-${DOWNLOAD_TEST_TENANT_ID:-}}"
API_KEY="${TEST_API_KEY:-}"

finish() {
  echo "LOAD_TEST_EXIT_CODE:$1"
  exit "$1"
}

while [[ $# -gt 0 ]]; do
  case $1 in
    --proxy-host) PROXY_HOST="$2"; shift 2 ;;
    --proxy-port) PROXY_PORT="$2"; shift 2 ;;
    --protocol) PROTOCOL="$2"; shift 2 ;;
    --tenant-id) TENANT_ID="$2"; shift 2 ;;
    --api-key) API_KEY="$2"; shift 2 ;;
    --phoenix-host) PHOENIX_HOST="$2"; shift 2 ;;
    --phoenix-port) PHOENIX_PORT="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Error: Unknown option '$1'"
      finish 2
      ;;
  esac
done

case "$PROTOCOL" in
  http1|http2|both) ;;
  *)
    echo "ERROR: Invalid protocol '$PROTOCOL'. Must be http1, http2, or both."
    finish 2
    ;;
esac

if [[ ! "$PROXY_PORT" =~ ^[0-9]+$ ]]; then
  echo "ERROR: Invalid proxy port '$PROXY_PORT'. Must be a positive integer."
  finish 2
fi

# API key from file, for hand runs.
if [ -z "$API_KEY" ] && [ -f "$PROJECT_DIR/.download_test_api_key" ]; then
  API_KEY="$(tr -d '[:space:]' < "$PROJECT_DIR/.download_test_api_key")"
elif [ -z "$API_KEY" ] && [ -f "$PROJECT_DIR/.load_test_api_key" ]; then
  API_KEY="$(tr -d '[:space:]' < "$PROJECT_DIR/.load_test_api_key")"
fi

# Prerequisites are checked HERE, before the runner touches a tenant setting:
# a run that dies half-way has already reconfigured a tenant somebody else is
# using.
if ! command -v docker &>/dev/null; then
  echo "ERROR: 'docker' not found on PATH. Maven runs in a sidecar container"
  echo "       (${MAVEN_IMAGE:-maven:3-eclipse-temurin-21}); there is no local JDK to fall back on."
  finish 2
fi

if [ -z "$API_KEY" ]; then
  echo "ERROR: API key not set. Use --api-key, TEST_API_KEY, or create"
  echo "       .download_test_api_key in the project root."
  finish 2
fi

if [ -z "$TENANT_ID" ]; then
  echo "ERROR: Tenant not set. Use --tenant-id or set LOAD_TEST_TENANT_ID."
  echo "       This is the Load Test tenant: the run mints a basic-auth"
  echo "       credential on it and attributes its traffic there."
  finish 2
fi

if ! nc -z "$PROXY_HOST" "$PROXY_PORT" 2>/dev/null; then
  echo "WARNING: Proxy at ${PROXY_HOST}:${PROXY_PORT} does not appear to be reachable."
fi

API_BASE_URL="${API_BASE_URL:-http://${PHOENIX_HOST}:${PHOENIX_PORT}}"

cd "$PROJECT_DIR" || finish 2

echo "=========================================="
echo "  AlterneraProxy Download Test Suite"
echo "=========================================="
echo ""
echo "  Proxy:    ${PROXY_HOST}:${PROXY_PORT}"
echo "  Phoenix:  ${PHOENIX_HOST}:${PHOENIX_PORT}"
echo "  Protocol: ${PROTOCOL}"
echo "  Tenant:   ${TENANT_ID}"
echo "  Maven:    ${MAVEN_IMAGE:-maven:3-eclipse-temurin-21} (docker)"
echo ""

if [ "$PROTOCOL" = "both" ]; then
  PROTOCOLS=(http1 http2)
else
  PROTOCOLS=("$PROTOCOL")
fi

WORST=0

for proto in "${PROTOCOLS[@]}"; do
  echo ""
  echo "=========================================="
  echo "  Download Test: ${proto}"
  echo "=========================================="

  # --no-deps-check: the release runner bundle (027) is pre-built and has no
  # git binary — the lock check would shell out to git for git-sourced deps.
  MIX_ENV="${MIX_ENV:-dev}" \
  PROXY_HOST="$PROXY_HOST" \
  PROXY_PORT="$PROXY_PORT" \
  API_BASE_URL="$API_BASE_URL" \
  TEST_API_KEY="$API_KEY" \
  LOAD_TEST_TENANT_ID="$TENANT_ID" \
    mix run --no-deps-check --no-start download_test/run_download.exs --protocol "$proto"
  CODE=$?

  # Worst outcome wins: 3 (could not run) beats 1 (differed) beats 0.
  if [ "$CODE" -gt "$WORST" ]; then
    WORST=$CODE
  fi
done

echo ""
echo "=========================================="
if [ "$WORST" -eq 0 ]; then
  echo "  OVERALL: PASSED"
else
  echo "  OVERALL: FAILED"
fi

finish "$WORST"
