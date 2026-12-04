#!/usr/bin/env bash
# Builds the JavaScript step's module, priv/javascript.wasm, from
# javascript_guest.c and prelude.js beside this script, the QuickJS
# sources (quickjs-ng) and the framework's guest interface header.
# The built file is committed with its checksum, so a build of the proxy,
# CI and the image need no WebAssembly toolchain; rerun this after changing
# the guest, the prelude or the header, and commit the module with them.
#
#   WASI_SDK=/path/to/wasi-sdk-34.0-arm64-macos WIZER=/path/to/wizer guest/build.sh
#
# Pinned, and any other version is refused, so the same sources give the
# same module:
#
#   wasi-sdk 34.0  https://github.com/WebAssembly/wasi-sdk/releases/tag/wasi-sdk-34
#   Wizer 10.0.0   cargo install wizer --version 10.0.0 --features env_logger,structopt
#   QuickJS        quickjs-ng 0.18.0, fetched by this script and checked
#                  against QUICKJS_SHA256 below (QUICKJS_TARBALL names a
#                  copy already on disk instead)
#
# Bumping a pinned source? Update priv/THIRD_PARTY_NOTICES.txt with it: it
# names each version and carries its licence text.
#
# KEEP_UNSTRIPPED=/some/path also writes the module with its function
# names, for reading trap backtraces; never commit that one.
set -euo pipefail

WANT_WASI_SDK="34.0"
WANT_WIZER="wizer 10.0.0"
QUICKJS_VERSION="0.18.0"
QUICKJS_URL="https://github.com/quickjs-ng/quickjs/archive/refs/tags/v${QUICKJS_VERSION}.tar.gz"
QUICKJS_SHA256="28bcd89aa3683fd2a946537e5ce3f11cc46b5cbf3383c7561aaef3df5ff9f1dd"

here="$(cd "$(dirname "$0")" && pwd)"
package="$(cd "$here/.." && pwd)"
framework="$(cd "$package/../alternera_plugin_wasm_framework" && pwd)"
out="$package/priv/javascript.wasm"

if [ -z "${WASI_SDK:-}" ] || [ ! -x "$WASI_SDK/bin/clang" ]; then
  echo "Set WASI_SDK to an unpacked wasi-sdk $WANT_WASI_SDK" >&2
  exit 1
fi
have="$(head -n 1 "$WASI_SDK/VERSION")"
if [ "$have" != "$WANT_WASI_SDK" ]; then
  echo "wasi-sdk $WANT_WASI_SDK is required, $WASI_SDK is $have" >&2
  exit 1
fi

if [ -z "${WIZER:-}" ] || [ ! -x "$WIZER" ]; then
  echo "Set WIZER to the $WANT_WIZER binary" >&2
  exit 1
fi
have="$("$WIZER" --version)"
if [ "$have" != "$WANT_WIZER" ]; then
  echo "$WANT_WIZER is required, $WIZER is $have" >&2
  exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

tarball="${QUICKJS_TARBALL:-$work/quickjs.tar.gz}"
if [ ! -f "$tarball" ]; then
  curl --fail --silent --show-error --location --output "$tarball" "$QUICKJS_URL"
fi
got="$(shasum -a 256 "$tarball" | cut -d ' ' -f 1)"
if [ "$got" != "$QUICKJS_SHA256" ]; then
  echo "$tarball is not quickjs-ng $QUICKJS_VERSION: SHA-256 $got, want $QUICKJS_SHA256" >&2
  exit 1
fi
tar -xzf "$tarball" -C "$work"
quickjs="$work/quickjs-$QUICKJS_VERSION"

# A reactor (no main; _initialize sets up the C library), optimised, with
# a 1 MiB shadow stack placed first in memory, so running past it traps
# instead of overwriting data (the engine's own limit, ALT_MAX_STACK, stops
# a script's recursion well before). No debug information and no paths of
# the machine the build ran on.
cflags=(
  --target=wasm32-wasip1
  -O2
  -std=gnu23
  -mexec-model=reactor
  -DNDEBUG
  -D_GNU_SOURCE
  -D_WASI_EMULATED_SIGNAL
  -I"$quickjs"
  -I"$framework/c_src"
  -I"$here"
  -ffile-prefix-map="$work"=.
  -ffile-prefix-map="$here"=.
  -ffile-prefix-map="$framework"=.
  -Wno-embedded-directive
)
ldflags=(
  -Wl,-z,stack-size=1048576
  -Wl,--stack-first
  -lwasi-emulated-signal
)
sources=(
  "$here/javascript_guest.c"
  "$quickjs/libregexp.c"
  "$quickjs/libunicode.c"
  "$quickjs/dtoa.c"
)

"$WASI_SDK/bin/clang" "${cflags[@]}" "${sources[@]}" "${ldflags[@]}" \
  -Wl,--strip-all -o "$work/raw.wasm"

# Pre-initialise: run alternera_preinit (the engine, the context and the
# prelude) and write the module with that memory. The imports are stubs
# here; the init function calls none of them.
"$WIZER" "$work/raw.wasm" \
  --allow-wasi \
  --inherit-stdio false \
  --init-func alternera_preinit \
  --preload "alternera=$here/host_stub.wat" \
  -o "$out"

if [ -n "${KEEP_UNSTRIPPED:-}" ]; then
  "$WASI_SDK/bin/clang" "${cflags[@]}" "${sources[@]}" "${ldflags[@]}" -o "$work/named.wasm"
  "$WIZER" "$work/named.wasm" --allow-wasi --inherit-stdio false \
    --init-func alternera_preinit --preload "alternera=$here/host_stub.wat" \
    -o "$KEEP_UNSTRIPPED"
fi

shasum -a 256 "$out" | sed "s|  .*|  javascript.wasm|" > "$out.sha256"
cat "$out.sha256"
