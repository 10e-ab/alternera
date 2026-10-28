#!/bin/bash
#
# One-time preparation for the HTTP Garden conformance suites.
#
# Clones the HTTP Garden at its pinned SHA and builds the reference
# transducers plus the driver image. This is a SEPARATE step, not part of a
# run, because every garden image compiles its target from source under
# clang with ASan/UBSan at -O0 — the first build is tens of minutes and
# several GB, and a conformance run that sometimes takes 40 minutes longer
# than usual is exactly what the Observatory's port timeout exists to kill.
#
# Idempotent: re-running with everything present does nothing but check.
#
# Usage:
#   ./conformance/http_garden_prepare.sh [--refs haproxy,nginx_proxy,pound] [--force]
#
# Environment:
#   HTTP_GARDEN_DIR   where to clone (default conformance/vendor/http-garden)
#   HTTP_GARDEN_REFS  reference transducers (default haproxy,nginx_proxy,pound)
#   HTTP_GARDEN_IMAGE driver image name (default garden-tools)
#
# Disk: the soil base is ~1.9 GB and each reference ~2-2.7 GB on top of it.
# Budget ~10 GB.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Keep in step with @garden_sha in lib/alternera_proxy/conformance/http_garden_runner.ex.
GARDEN_SHA="b417e806c1b15e8ea0b9312f81a91fbdcbc7a83e"
GARDEN_REPO="https://github.com/narfindustries/http-garden"

GARDEN_DIR="${HTTP_GARDEN_DIR:-$PROJECT_DIR/conformance/vendor/http-garden}"
REFS="${HTTP_GARDEN_REFS:-haproxy,nginx_proxy,pound}"
DRIVER_IMAGE="${HTTP_GARDEN_IMAGE:-garden-tools}"
COMPOSE_PROJECT="http-garden"
FORCE=0

while [[ $# -gt 0 ]]; do
  case $1 in
    --refs) REFS="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --help)
      sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done

IFS=',' read -r -a REF_ARRAY <<< "$REFS"

if ! command -v docker &>/dev/null; then
  echo "ERROR: docker is required"
  exit 2
fi

echo "HTTP Garden preparation"
echo "  checkout: $GARDEN_DIR @ ${GARDEN_SHA:0:8}"
echo "  refs:     ${REF_ARRAY[*]}"
echo "  driver:   $DRIVER_IMAGE"
echo

# ── 1. the checkout, pinned ───────────────────────────────────────────
if [ -d "$GARDEN_DIR/.git" ]; then
  CURRENT="$(git -C "$GARDEN_DIR" rev-parse HEAD 2>/dev/null || echo none)"
  if [ "$CURRENT" != "$GARDEN_SHA" ]; then
    echo "==> checkout is at ${CURRENT:0:8}, moving to ${GARDEN_SHA:0:8}"
    git -C "$GARDEN_DIR" fetch --depth 50 origin || { echo "ERROR: fetch failed"; exit 2; }
    git -C "$GARDEN_DIR" checkout -q "$GARDEN_SHA" || { echo "ERROR: checkout failed"; exit 2; }
  else
    echo "==> checkout already at ${GARDEN_SHA:0:8}"
  fi
else
  echo "==> cloning $GARDEN_REPO"
  mkdir -p "$(dirname "$GARDEN_DIR")"
  git clone -q "$GARDEN_REPO" "$GARDEN_DIR" || { echo "ERROR: clone failed"; exit 2; }
  git -C "$GARDEN_DIR" checkout -q "$GARDEN_SHA" || { echo "ERROR: checkout failed"; exit 2; }
fi

# ── 2. the driver image ───────────────────────────────────────────────
if [ "$FORCE" = "1" ] || ! docker image inspect "$DRIVER_IMAGE" &>/dev/null; then
  echo "==> building $DRIVER_IMAGE"
  docker build -t "$DRIVER_IMAGE" "$SCRIPT_DIR/http_garden" || { echo "ERROR: driver image build failed"; exit 2; }
else
  echo "==> $DRIVER_IMAGE already present"
fi

# ── 3. the reference transducers ──────────────────────────────────────
NEEDED=()
for ref in "${REF_ARRAY[@]}"; do
  if [ "$FORCE" = "1" ] || ! docker image inspect "${COMPOSE_PROJECT}-${ref}" &>/dev/null; then
    NEEDED+=("$ref")
  fi
done

if [ ${#NEEDED[@]} -eq 0 ]; then
  echo "==> all reference images already present"
else
  echo "==> building ${NEEDED[*]} from source — this takes TENS OF MINUTES"
  echo "    (every garden image compiles its target under clang + ASan at -O0)"
  ( cd "$GARDEN_DIR" && ./garden.sh build_seq "${NEEDED[@]}" ) || {
    echo "ERROR: garden build failed for ${NEEDED[*]}"
    echo "       If one reference will not build on this platform, drop it:"
    echo "         HTTP_GARDEN_REFS=<the ones that work> ./conformance/http_garden_prepare.sh"
    echo "       The suite's verdict rule works with two references."
    exit 2
  }
fi

# ── 4. report ─────────────────────────────────────────────────────────
echo
echo "Ready. Images:"
docker images --format '{{.Repository}}:{{.Tag}} {{.Size}}' \
  | grep -E "^(${COMPOSE_PROJECT}-|${DRIVER_IMAGE}:)" \
  | sed 's/^/  /' || true
echo
echo "Run the suite with:"
echo "  ./conformance/run_conformance.sh http-garden-reverse"
