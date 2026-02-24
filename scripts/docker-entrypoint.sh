#!/bin/sh
set -e

git config --global --add safe.directory /app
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
  NODE_NAME="${NODE_NAME:-reactive_proxy@127.0.0.1}"
  # NODE_NAME must be in the form name@host
  case "$NODE_NAME" in
    *@*) ;;
    *) echo "ERROR: NODE_NAME must contain '@host' suffix (got: $NODE_NAME)" >&2; exit 1 ;;
  esac
  exec elixir --name "$NODE_NAME" -S mix phx.server
else
  exec mix phx.server
fi
