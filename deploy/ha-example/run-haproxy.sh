#!/bin/sh
# Run the NATIVE HAProxy for the HA example (see haproxy-native.cfg for why
# native). Foreground by default; pass -D to daemonize (then stop with:
# kill $(cat /tmp/alternera-ha-haproxy.pid)).
set -eu

cd -P -- "$(dirname -- "$0")"

if ! command -v haproxy >/dev/null 2>&1; then
  echo "haproxy not found — install it first (macOS: brew install haproxy)" >&2
  exit 1
fi

exec haproxy -f haproxy-native.cfg -p /tmp/alternera-ha-haproxy.pid "$@"
