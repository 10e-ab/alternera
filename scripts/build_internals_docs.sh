#!/usr/bin/env bash
# Build docs/internals into docs/internals/build/index.html (self-contained,
# diagrams inlined) and regenerate the committed diagram SVGs.
#
# Every diagram is a Mermaid block inline in its chapter — that block is the
# single source. asciidoctor-diagram renders it (via the Mermaid CLI, mmdc)
# into docs/internals/chapters/images/<target>.svg, which is COMMITTED: GitHub
# does not run Mermaid for AsciiDoc, so each chapter carries an
# `ifdef::env-github[]` fallback that shows the committed SVG there. Edit the
# block, run this script, commit the chapter and the regenerated SVG together.
#
# Needs asciidoctor with the asciidoctor-diagram gem, and mmdc
# (@mermaid-js/mermaid-cli).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/docs/internals"
OUT="$SRC/build"
IMAGES="$SRC/chapters/images"

find_asciidoctor() {
  # The asdf shim refuses to run when no ruby version is pinned for the
  # directory; fall back to the Homebrew gem binary, then to any shim.
  if [[ -n "${ASCIIDOCTOR:-}" ]]; then echo "$ASCIIDOCTOR"; return; fi
  local brew
  brew="$(ls /opt/homebrew/lib/ruby/gems/*/bin/asciidoctor 2>/dev/null | sort -V | tail -1 || true)"
  if [[ -n "$brew" && -x "$brew" ]]; then echo "$brew"; return; fi
  command -v asciidoctor || { echo "asciidoctor not found" >&2; exit 1; }
}

ASCIIDOCTOR_BIN="$(find_asciidoctor)"
command -v mmdc >/dev/null || { echo "mmdc (Mermaid CLI) not found" >&2; exit 1; }

mkdir -p "$OUT" "$IMAGES"

"$ASCIIDOCTOR_BIN" \
  -r asciidoctor-diagram \
  --failure-level WARN \
  -a data-uri \
  -a imagesoutdir="$IMAGES" \
  -a diagram-cachedir="$OUT/.asciidoctor/diagram" \
  -D "$OUT" \
  "$SRC/index.adoc" "$SRC/plugins.adoc"

echo "diagrams: $(ls "$IMAGES"/*.svg | wc -l | tr -d ' ') svg in $IMAGES"
echo "built $OUT/index.html and $OUT/plugins.html"
