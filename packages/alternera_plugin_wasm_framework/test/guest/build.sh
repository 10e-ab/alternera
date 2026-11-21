#!/usr/bin/env bash
# Builds the framework's test guest (test_guest.c on c_src/alternera_guest.h)
# into test/fixtures/test_guest.wasm, the module the package's own tests run.
# The built file is committed, so a test run needs no WebAssembly toolchain;
# rerun this after changing test_guest.c or the header, and commit both.
#
#   WASI_SDK=/path/to/wasi-sdk-34.0-arm64-macos test/guest/build.sh
#
# Pinned to wasi-sdk 34.0 (its VERSION file says so); any other version is
# refused, so the same sources give the same module. wasi-sdk 34 for arm64
# macOS: https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-34/wasi-sdk-34.0-arm64-macos.tar.gz
# (SHA-256 9c59398106b417f8f14913380fdf0097a8cc0ff4af9eb3ce0065a859e88d49e9).
set -euo pipefail

WANT="34.0"
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/../fixtures/test_guest.wasm"

if [ -z "${WASI_SDK:-}" ] || [ ! -x "$WASI_SDK/bin/clang" ]; then
  echo "Set WASI_SDK to an unpacked wasi-sdk $WANT" >&2
  exit 1
fi

have="$(head -n 1 "$WASI_SDK/VERSION")"
if [ "$have" != "$WANT" ]; then
  echo "wasi-sdk $WANT is required, $WASI_SDK is $have" >&2
  exit 1
fi

# A reactor (no main; _initialize sets up the C library), optimised, with
# an explicit stack and no debug information or names: the build holds no
# path of the machine it ran on.
"$WASI_SDK/bin/clang" \
  --target=wasm32-wasip1 \
  -O2 \
  -mexec-model=reactor \
  -ffile-prefix-map="$here"=. \
  -Wl,-z,stack-size=65536 \
  -Wl,--strip-all \
  -o "$out" \
  "$here/test_guest.c"

shasum -a 256 "$out" | sed "s|  .*|  test_guest.wasm|" > "$out.sha256"
cat "$out.sha256"
