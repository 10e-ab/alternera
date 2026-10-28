#!/usr/bin/env bash
# Guards the size of the user guide's diagram bundle.
#
# `mix assets.deploy` builds assets/js/docs.js with esbuild code splitting
# into priv/static/assets/js/docs/: docs.js (mermaid's core) plus one chunk
# per diagram type, fetched on demand. This script sums the gzip size of the
# entry and of every chunk the ALLOWED diagram types need (sequence,
# flowchart, state — the set AlterneraProxyWeb.UserDocs.Builder accepts) and
# fails when the sum passes the budget, or when the entry alone is too big.
# Adding a diagram type means extending the Builder's list, ROOT_PREFIXES
# below and, if needed, the budget, in the same change.
set -euo pipefail

TOTAL_LIMIT=1000000
ENTRY_LIMIT=100000
DIR="${DOCS_BUNDLE_DIR:-priv/static/assets/js/docs}"
DRY_RUN=0

usage() {
  cat <<USAGE
Usage: scripts/check_docs_bundle_size.sh [--dry-run] [--help]

Sums the gzip size of $DIR/docs.js and the chunks that render the allowed
mermaid diagram types, and fails above $TOTAL_LIMIT bytes in total or
$ENTRY_LIMIT bytes for docs.js alone.

  --dry-run   print the chunk list and the sizes, exit 0 even above the limit
  --help      this text

Environment: DOCS_BUNDLE_DIR overrides the bundle directory.
USAGE
}

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --help|-h) usage; exit 0 ;;
    *) echo "unknown argument: $arg" >&2; usage >&2; exit 64 ;;
  esac
done

if [ ! -f "$DIR/docs.js" ]; then
  echo "check_docs_bundle_size: $DIR/docs.js not found; run 'mix esbuild docs' first" >&2
  exit 1
fi

gzip_size() { gzip -9 -c "$1" | wc -c | tr -d ' '; }

# esbuild names the chunk that registers a diagram type after it
# (sequenceDiagram-*.js, flowDiagram-*.js, stateDiagram*-*.js); flow and
# state diagrams also load the dagre layout chunk on demand. Everything a
# root statically imports (`from "./chunk-…"`) is needed with it, so walk
# the import graph from those roots. Plain lists, not associative arrays:
# macOS ships bash 3.2.
ROOT_PREFIXES="sequenceDiagram- flowDiagram- stateDiagram- stateDiagram-v2- dagre-"
needed=""
queue=""

add_needed() {
  case " $needed " in
    *" $1 "*) ;;
    *) needed="$needed $1"; queue="$queue $1" ;;
  esac
}

for prefix in $ROOT_PREFIXES; do
  found=0
  for file in "$DIR"/"$prefix"*.js; do
    [ -f "$file" ] || continue
    found=1
    add_needed "$(basename "$file")"
  done
  if [ "$found" = 0 ]; then
    echo "check_docs_bundle_size: no chunk named $prefix*.js in $DIR (mermaid layout changed?)" >&2
    exit 1
  fi
done

while [ -n "$queue" ]; do
  set -- $queue
  current="$1"; shift
  queue="$*"
  for dep in $(grep -o 'from *"\./[^"]*\.js"' "$DIR/$current" 2>/dev/null | sed -E 's/.*"\.\/([^"]*)"/\1/' || true); do
    add_needed "$dep"
  done
done

entry_size=$(gzip_size "$DIR/docs.js")
total=$entry_size
printf '%10s  %s\n' "$entry_size" "docs.js"
for chunk in $(printf '%s\n' $needed | sort); do
  size=$(gzip_size "$DIR/$chunk")
  total=$((total + size))
  printf '%10s  %s\n' "$size" "$chunk"
done
echo "gzip total: $total bytes (limit $TOTAL_LIMIT); entry: $entry_size bytes (limit $ENTRY_LIMIT)"

status=0
if [ "$entry_size" -gt "$ENTRY_LIMIT" ]; then
  echo "check_docs_bundle_size: docs.js exceeds the entry budget" >&2; status=1
fi
if [ "$total" -gt "$TOTAL_LIMIT" ]; then
  echo "check_docs_bundle_size: bundle exceeds the total budget" >&2; status=1
fi
if [ "$DRY_RUN" = 1 ]; then exit 0; fi
exit $status
