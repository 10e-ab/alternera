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

# The script re-renders every diagram, so a different Mermaid restyles every
# committed SVG. Pin the CLI and the mermaid library it resolved: the CLI
# takes mermaid as ^12.0.0, so the CLI version alone does not fix the output.
MMDC_VERSION="12.2.0"
MERMAID_VERSION="12.3.0"

check_mermaid_versions() {
  local cli_dir mmdc_version mermaid_version
  mmdc_version="$(mmdc --version)"
  cli_dir="$(npm root -g)/@mermaid-js/mermaid-cli"
  mermaid_version="$(node -p "require('$cli_dir/node_modules/mermaid/package.json').version" 2>/dev/null || echo unknown)"
  if [[ "$mmdc_version" != "$MMDC_VERSION" || "$mermaid_version" != "$MERMAID_VERSION" ]]; then
    echo "need Mermaid CLI $MMDC_VERSION with mermaid $MERMAID_VERSION, found $mmdc_version with mermaid $mermaid_version" >&2
    echo "see docs/internals/README.md, Setup" >&2
    exit 1
  fi
}

check_mermaid_versions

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
