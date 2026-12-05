#!/bin/sh
set -e

git config --global --add safe.directory /app

# Ensure deps match the lockfile. --check-locked does a fast local-only check
# (no Hex.pm network call) and only falls back to a full `mix deps.get` when
# the lockfile has genuinely changed — e.g. after a new dep was added.
# This avoids network dependency on every restart and prevents silent version
# drift in air-gapped / network-restricted environments.
mix deps.get --check-locked || mix deps.get

# Same for the JS packages esbuild bundles. assets/node_modules lives in the
# bind-mounted host checkout, so nothing else installs it; a package added to
# package.json otherwise fails the watcher with `Could not resolve "<pkg>"`.
# npm writes node_modules/.package-lock.json on every install, so a lockfile
# newer than it (or a missing one) means an install is due.
if [ ! -f assets/node_modules/.package-lock.json ] ||
   [ assets/package-lock.json -nt assets/node_modules/.package-lock.json ]; then
  npm ci --prefix assets
fi

# The WebAssembly host program in the image (ALTERNERA_WASM_HOST_PATH, set by
# Dockerfile.dev) was built from the framework's crate at the version mix.lock
# pinned at image build time; the framework the container runs is in deps/
# (or in the alternera-wasm checkout ALTERNERA_WASM_PATH names). Once that
# crate differs, the image's binary may speak an older protocol or miss a fix.
# Drop the image's binary then, so the port runtime takes the framework's own
# build (`mix alternera.wasm_host`) or says none is there, never silently runs
# the stale one.
if [ -n "${ALTERNERA_WASM_PATH:-}" ]; then
  wasm_host_crate="$ALTERNERA_WASM_PATH/alternera_plugin_wasm_framework/native/alternera_wasm_host"
else
  wasm_host_crate=deps/alternera_plugin_wasm_framework/native/alternera_wasm_host
fi
if [ -n "${ALTERNERA_WASM_HOST_PATH:-}" ] && [ -f "$ALTERNERA_WASM_HOST_PATH.crate.sha256" ]; then
  built=$(cat "$ALTERNERA_WASM_HOST_PATH.crate.sha256")
  mounted=$(scripts/wasm_host_crate_digest.sh "$wasm_host_crate" 2>/dev/null || echo none)
  if [ "$built" != "$mounted" ]; then
    echo "WARNING: the image's WebAssembly host program was built from another" >&2
    echo "version of $wasm_host_crate; not using it." >&2
    echo "Rebuild the image (docker compose build app) for the port runtime." >&2
    unset ALTERNERA_WASM_HOST_PATH
  fi
fi

mix ecto.migrate
mix run priv/repo/seeds.exs

if [ -n "$ERLANG_COOKIE" ]; then
  # Write cookie to file (not cmdline args) to avoid /proc/<pid>/cmdline exposure.
  # The cookie remains visible via `env` inside the container to anyone who can exec in.
  # For stricter isolation, use Docker secrets mounted as a file and read directly,
  # bypassing the environment entirely.
  (umask 177 && printf '%s' "$ERLANG_COOKIE" > "$HOME/.erlang.cookie")
  unset ERLANG_COOKIE

  # NODE_NAME defaults to loopback — sufficient for local RPC/hot-reload.
  # Override for multi-node clustering or remote IEx from outside the container.
  NODE_NAME="${NODE_NAME:-alternera@127.0.0.1}"
  # NODE_NAME must be in the form name@host
  case "$NODE_NAME" in
    *@*) ;;
    *) echo "ERROR: NODE_NAME must contain '@host' suffix (got: $NODE_NAME)" >&2; exit 1 ;;
  esac
  exec elixir --name "$NODE_NAME" -S mix phx.server
else
  exec mix phx.server
fi
