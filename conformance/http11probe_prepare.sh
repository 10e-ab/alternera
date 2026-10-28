#!/bin/bash
#
# One-time preparation for the http11probe conformance suites.
#
# Clones Http11Probe at its pinned SHA, builds the CLI into a docker image,
# and takes a snapshot of the published comparison grid. A SEPARATE step,
# not part of a run, for the usual reason: the first build pulls the .NET
# SDK image (~1 GB) and restores NuGet packages, and a conformance run that
# occasionally takes ten minutes longer than usual is what the Observatory's
# port timeout exists to kill.
#
# Idempotent: re-running with everything present does nothing but check.
#
# Usage:
#   ./conformance/http11probe_prepare.sh [--force] [--skip-grid]
#
# Environment:
#   HTTP11PROBE_DIR    where to clone (default conformance/vendor/http11probe)
#   HTTP11PROBE_IMAGE  image name (default http11probe)
#
# Disk: ~1.1 GB for the SDK image during the build, ~250 MB for the result.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Keep in step with @probe_sha in lib/alternera_proxy/conformance/http11_probe_runner.ex.
PROBE_SHA="d4bc93f2843ac77fcaae71f25069ce1534952e1a"
PROBE_REPO="https://github.com/MDA2AV/Http11Probe"

# The published matrix of 40+ reference servers. Snapshotted at prepare
# time so a run needs no network and an offline runner still reports the
# yardstick, labelled with the commit it came from.
GRID_URL="https://www.http-probe.com/probe/data.js"

PROBE_DIR="${HTTP11PROBE_DIR:-$PROJECT_DIR/conformance/vendor/http11probe}"
GRID_FILE="$PROJECT_DIR/conformance/vendor/http11probe-grid.json"
IMAGE="${HTTP11PROBE_IMAGE:-http11probe}"
FORCE=0
SKIP_GRID=0

while [[ $# -gt 0 ]]; do
  case $1 in
    --force) FORCE=1; shift ;;
    --skip-grid) SKIP_GRID=1; shift ;;
    --help)
      sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done

if ! command -v docker &>/dev/null; then
  echo "ERROR: docker is required"
  exit 2
fi

TAG="${PROBE_SHA:0:8}"

echo "Http11Probe preparation"
echo "  checkout: $PROBE_DIR @ $TAG"
echo "  image:    $IMAGE:$TAG"
echo

# ── 1. the checkout, pinned ───────────────────────────────────────────
# The corpus and every verdict live in the checkout, so a bump moves the
# baseline with no code change. Treat one as a deliberate re-baseline.
if [ -d "$PROBE_DIR/.git" ]; then
  CURRENT="$(git -C "$PROBE_DIR" rev-parse HEAD 2>/dev/null || echo none)"
  if [ "$CURRENT" != "$PROBE_SHA" ]; then
    echo "==> checkout is at ${CURRENT:0:8}, moving to $TAG"
    git -C "$PROBE_DIR" fetch origin || { echo "ERROR: fetch failed"; exit 2; }
    git -C "$PROBE_DIR" checkout -q "$PROBE_SHA" || { echo "ERROR: checkout failed"; exit 2; }
  else
    echo "==> checkout already at $TAG"
  fi
else
  echo "==> cloning $PROBE_REPO"
  mkdir -p "$(dirname "$PROBE_DIR")"
  git clone -q "$PROBE_REPO" "$PROBE_DIR" || { echo "ERROR: clone failed"; exit 2; }
  git -C "$PROBE_DIR" checkout -q "$PROBE_SHA" || { echo "ERROR: checkout failed"; exit 2; }
fi

# ── 2. the image ──────────────────────────────────────────────────────
if [ "$FORCE" = "1" ] || ! docker image inspect "$IMAGE:$TAG" &>/dev/null; then
  echo "==> building $IMAGE:$TAG (first build pulls the .NET SDK image)"
  docker build -t "$IMAGE:$TAG" -t "$IMAGE:latest" \
    -f "$SCRIPT_DIR/http11probe/Dockerfile" "$PROBE_DIR" || {
    echo "ERROR: image build failed"
    exit 2
  }
else
  echo "==> $IMAGE:$TAG already present"
  docker tag "$IMAGE:$TAG" "$IMAGE:latest"
fi

# ── 3. the comparison grid ────────────────────────────────────────────
# Best effort by design: the suite runs without it, and reports "no grid
# snapshot" rather than failing. Distilled here (12 MB of per-case results
# → a few KB of per-server summaries) so a run never parses the big file.
if [ "$SKIP_GRID" = "1" ]; then
  echo "==> skipping the grid snapshot (--skip-grid)"
elif ! command -v curl &>/dev/null || ! command -v python3 &>/dev/null; then
  echo "==> skipping the grid snapshot (needs curl and python3)"
elif [ "$FORCE" != "1" ] && [ -f "$GRID_FILE" ]; then
  echo "==> grid snapshot already present ($GRID_FILE)"
else
  echo "==> fetching the published grid"
  RAW="$(mktemp)"
  if curl -sSL -m 120 -o "$RAW" "$GRID_URL"; then
    python3 - "$RAW" "$GRID_FILE" <<'PY'
import json, sys, datetime

raw = open(sys.argv[1], encoding="utf-8").read()
start, end = raw.find("{"), raw.rfind("}")
data = json.loads(raw[start:end + 1])

servers = {}
for server in data.get("servers", []):
    name = server.get("name") or server.get("server")
    summary = server.get("summary")
    if name and summary:
        servers[name] = summary

snapshot = {
    "commit": data.get("commit"),
    "fetched_at": datetime.datetime.now(datetime.UTC).isoformat().replace("+00:00", "Z"),
    "source": "https://www.http-probe.com/probe/data.js",
    "servers": servers,
}
with open(sys.argv[2], "w", encoding="utf-8") as out:
    json.dump(snapshot, out, indent=2, sort_keys=True)
print(f"    {len(servers)} reference servers")
PY
    [ $? -eq 0 ] || echo "    could not parse the grid — the suite will report no snapshot"
  else
    echo "    could not fetch the grid — the suite will report no snapshot"
  fi
  rm -f "$RAW"
fi

# ── 4. report ─────────────────────────────────────────────────────────
echo
echo "Ready:"
docker images --format '{{.Repository}}:{{.Tag}} {{.Size}}' | grep "^${IMAGE}:" | sed 's/^/  /'
[ -f "$GRID_FILE" ] && echo "  grid snapshot: $GRID_FILE"
echo
echo "Run the suite with:"
echo "  ./conformance/run_conformance.sh http11probe-reverse"
