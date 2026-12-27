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

# The WebAssembly port runtime's host program goes into the framework's
# priv/native/<target>/ under deps/, a volume, so it follows the framework's
# version: fetched from its release when missing (a new version comes with a
# new deps/ entry). Without it the language steps fall back to wasmex.
mix alternera.wasm_host --check >/dev/null 2>&1 \
  || mix alternera.wasm_host --fetch \
  || echo "WARNING: no WebAssembly host program; the language steps run on wasmex." >&2

mix ecto.migrate
mix run priv/repo/seeds.exs

# Start the application as permanent (mix.exs reads this): if it ever stops,
# the VM exits and the compose file's `restart: unless-stopped` starts the
# container again. Without it `mix phx.server` keeps the VM alive after the
# application has shut down, the container reads "Up" and nothing listens.
# Exported only here, so the mix tasks above start as they always did.
export ALTERNERA_START_PERMANENT=true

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
  # The host part of a node name does not choose the listen address: by
  # default epmd and the distribution port listen on every interface, and
  # this container usually runs on the host's network. A node named by
  # loopback can only be reached from this host anyway, so bind both there.
  # A NODE_NAME with another host is the operator asking for a cluster, and
  # stays open on that network, guarded by ERLANG_COOKIE.
  case "$NODE_NAME" in
    *@127.0.0.1)
      export ERL_EPMD_ADDRESS=127.0.0.1
      exec elixir --name "$NODE_NAME" \
        --erl "-kernel inet_dist_use_interface {127,0,0,1}" -S mix phx.server
      ;;
  esac
  exec elixir --name "$NODE_NAME" -S mix phx.server
else
  exec mix phx.server
fi
