#!/usr/bin/env bash
# Writes vendor/my_script_core, the Gleam package as compiled Erlang: what a
# build of the proxy uses, so that it needs no Gleam compiler.
set -euo pipefail
cd "$(dirname "$0")/core"
gleam export hex-tarball
rm -rf ../vendor/my_script_core
mkdir -p ../vendor/my_script_core
tar -xOf build/my_script_core-*.tar contents.tar.gz | tar -xzf - -C ../vendor/my_script_core
