#!/usr/bin/env bash
# Builds the example module json-transform (src/lib.rs on the framework's
# alternera-guest crate) into priv/examples/json_transform.wasm, beside its
# SHA-256. The built file is committed, so a build of the proxy needs no
# Rust toolchain; rerun this after changing the module or the crate, and
# commit the module with them.
#
#   guest/json-transform/build.sh
#
# Pinned to Rust 1.100.0 with the wasm32-wasip1 target (rustup target add
# wasm32-wasip1); any other version is refused, so the same sources give
# the same module. The crates come from Cargo.lock (--locked).
# After a Cargo.lock change, run scripts/rust_third_party_notices.py and
# commit priv/examples/THIRD_PARTY_NOTICES.txt with it.
#
# Byte-identical builds, on any machine and from any checkout: cargo
# derives each local crate's symbol hashes from its absolute path, which
# reorders the linked module, so the sources are copied to one fixed
# directory, BUILD_ROOT, and built there; every path left in the module
# is remapped. The release profile strips debug information but keeps the
# function names, which a trap's backtrace shows.
set -euo pipefail

WANT="1.100.0"
TARGET="wasm32-wasip1"
BUILD_ROOT="/tmp/alternera-guest-build"
MODULE="alternera_plugin_wasm_module/guest/json-transform"
ARTIFACT="json_transform.wasm"

here="$(cd "$(dirname "$0")" && pwd -P)"
package="$(cd "$here/../.." && pwd -P)"
packages="$(cd "$package/.." && pwd -P)"
out="$package/priv/examples/$ARTIFACT"

have="$(rustc --version)"
case "$have" in
  "rustc $WANT "*) ;;
  *)
    echo "Rust $WANT is required, rustc is $have" >&2
    exit 1
    ;;
esac
if [ ! -d "$(rustc --print sysroot)/lib/rustlib/$TARGET" ]; then
  echo "The $TARGET target is missing: rustup target add $TARGET" >&2
  exit 1
fi

if ! mkdir "$BUILD_ROOT" 2>/dev/null; then
  echo "$BUILD_ROOT exists: another build is running, or one was cut short (then remove it)" >&2
  exit 1
fi
trap 'rm -rf "$BUILD_ROOT"' EXIT

# The sources, at the same places relative to each other as in packages/.
copy() {
  mkdir -p "$BUILD_ROOT/packages/$1"
  cp -R "$packages/$1/Cargo.toml" "$packages/$1/src" "$BUILD_ROOT/packages/$1/"
  if [ -f "$packages/$1/Cargo.lock" ]; then cp "$packages/$1/Cargo.lock" "$BUILD_ROOT/packages/$1/"; fi
}
copy alternera_plugin_wasm_framework/guest/rust/alternera-guest
copy "$MODULE"
crate="$BUILD_ROOT/packages/$MODULE"

# Where cargo unpacks the crates (CARGO_HOME, or a version manager's own).
registry="$(cargo metadata --manifest-path "$crate/Cargo.toml" --format-version 1 --locked |
  grep -o '"manifest_path":"[^"]*/registry/src/[^/"]*/' | head -n 1 |
  sed 's/"manifest_path":"//; s|/$||')"
if [ -z "$registry" ]; then
  echo "Could not find where cargo keeps the crates' sources" >&2
  exit 1
fi

# Only these flags, which replace any RUSTFLAGS or config rustflags, and
# survive a path with spaces. The last prefix that matches wins: the home
# directory catches anything the others miss.
flags=(
  "--remap-path-prefix=$HOME=home"
  "--remap-path-prefix=$registry=registry"
  "--remap-path-prefix=$BUILD_ROOT/packages=packages"
)
CARGO_ENCODED_RUSTFLAGS="$(IFS=$'\x1f'; echo "${flags[*]}")"
export CARGO_ENCODED_RUSTFLAGS
unset RUSTFLAGS CARGO_BUILD_RUSTFLAGS
export CARGO_TARGET_DIR="$BUILD_ROOT/target"
export CARGO_INCREMENTAL=0

cargo build \
  --manifest-path "$crate/Cargo.toml" \
  --release \
  --locked \
  --target "$TARGET"

mkdir -p "$(dirname "$out")"
cp "$CARGO_TARGET_DIR/$TARGET/release/$ARTIFACT" "$out"

shasum -a 256 "$out" | sed "s|  .*|  $ARTIFACT|" > "$out.sha256"
cat "$out.sha256"
