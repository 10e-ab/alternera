#!/usr/bin/env bash
# Verifies the 027 Observatory runner bundle contract (quickstart §1–2):
#   1. default image contains /app/runner with a RUNNER_MANIFEST
#   2. slim image (OBSERVATORY_RUNNER=0) contains no bundle
#   3. `mix run --no-start` works OFFLINE with zero compilation
#   4. load-test Mix.install resolves entirely from the pre-warmed cache
#
# Usage: scripts/verify_observatory_runner.sh [--skip-build]
#   --skip-build  reuse existing local tags (alternera-proxy:027-runner/-slim)
set -euo pipefail

cd "$(dirname "$0")/.."

FULL_TAG=alternera-proxy:027-runner
SLIM_TAG=alternera-proxy:027-slim
SKIP_BUILD=false
[ "${1:-}" = "--skip-build" ] && SKIP_BUILD=true

fail() { echo "❌ $1" >&2; exit 1; }
pass() { echo "✅ $1"; }

if [ "$SKIP_BUILD" = false ]; then
  echo "==> Building full image ($FULL_TAG)..."
  docker build -t "$FULL_TAG" .
  echo "==> Building slim image ($SLIM_TAG)..."
  docker build -t "$SLIM_TAG" --build-arg OBSERVATORY_RUNNER=0 .
fi

echo "==> 1. Manifest present in full image"
docker run --rm "$FULL_TAG" cat /app/runner/RUNNER_MANIFEST \
  | grep -q "runner_version=1" || fail "RUNNER_MANIFEST missing or malformed"
docker run --rm "$FULL_TAG" cat /app/runner/RUNNER_MANIFEST
pass "manifest present"

echo "==> 2. Slim image has no runner bundle"
if docker run --rm "$SLIM_TAG" test -e /app/runner 2>/dev/null; then
  fail "slim image unexpectedly contains /app/runner"
fi
pass "slim image is slim"

echo "==> 3. Offline mix run with zero compilation (network disabled)"
OUT=$(docker run --rm --network none -e HEX_OFFLINE=1 "$FULL_TAG" \
  bash -lc 'cd /app/runner && MIX_ENV=dev mix run --no-deps-check --no-start -e ":ok" 2>&1') \
  || fail "mix run failed:\n$OUT"
if echo "$OUT" | grep -qiE "compiling|deps.get|could not find"; then
  fail "mix run compiled or fetched at runtime:\n$OUT"
fi
pass "mix run --no-start is offline + compile-free"

echo "==> 4. Mix.install resolves from the pre-warmed cache (network disabled)"
# MIX_ENV=dev matters: Mix.install's cache hash includes the caller's env,
# and TestWorker spawns the runner with the manifest's env (dev).
OUT=$(docker run --rm --network none -e HEX_OFFLINE=1 -e MIX_ENV=dev \
  -e MIX_INSTALL_DIR=/app/runner/.mix_install "$FULL_TAG" \
  bash -lc 'cd /app/runner && elixir -e "{deps, _} = Code.eval_file(\"load_test/mix_install_deps.exs\"); Mix.install(deps); IO.puts(\"install-ok\")" 2>&1') \
  || fail "Mix.install failed offline:\n$OUT"
echo "$OUT" | grep -q "install-ok" || fail "Mix.install did not complete:\n$OUT"
if echo "$OUT" | grep -qiE "compiling|:hex" ; then
  fail "Mix.install compiled or hit the network:\n$OUT"
fi
pass "Mix.install cache is warm"

echo "==> 5. Conformance suite runners are on PATH and usable"
# The conformance suites resolve their runner as explicit env var -> PATH ->
# docker. A compiled release has no docker, so PATH is the only resolution
# that can work there: if these are missing the suites are silently
# docker-only in production.
docker run --rm "$FULL_TAG" bash -lc 'command -v h2spec >/dev/null' \
  || fail "h2spec is not on PATH in the runner image"
# testssl.sh reaches its etc/ data relative to its own real path, and needs
# hexdump + a DNS client present even for a --nodns scan, so --version is a
# genuine smoke test of all three.
OUT=$(docker run --rm "$FULL_TAG" bash -lc 'testssl.sh --version 2>&1') \
  || fail "testssl.sh is not runnable in the runner image:\n$OUT"
echo "$OUT" | grep -qi "testssl.sh version" \
  || fail "testssl.sh did not report a version (missing hexdump/dig/etc?):\n$OUT"
pass "h2spec and testssl.sh are present and runnable"

echo "==> 6. Runner tree writable by the app user (reports dirs)"
docker run --rm "$FULL_TAG" \
  bash -lc 'touch /app/runner/system_test/reports/.probe /app/runner/load_test/reports/.probe /app/runner/conformance/reports/.probe' \
  || fail "reports dirs not writable by app user"
pass "reports dirs writable"

echo ""
echo "All runner-bundle contract checks passed."
