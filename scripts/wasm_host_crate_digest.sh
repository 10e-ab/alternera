#!/bin/sh
# Prints one SHA-256 over the WebAssembly host program's crate in DIR (its
# sources, manifest, lock file and toolchain pin; cargo's target/ left out),
# so the dev image can tell whether the host binary it carries was built from
# the crate of the framework the container now runs. Dockerfile.dev runs it on
# the crate it builds, scripts/docker-entrypoint.sh on the one in deps/.
#
#   scripts/wasm_host_crate_digest.sh deps/alternera_plugin_wasm_framework/native/alternera_wasm_host
set -eu

cd "$1"
find . -type f ! -path './target/*' ! -name '.DS_Store' \
  | LC_ALL=C sort \
  | while IFS= read -r file; do sha256sum "$file"; done \
  | sha256sum \
  | cut -d' ' -f1
