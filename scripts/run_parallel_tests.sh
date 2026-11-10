#!/usr/bin/env bash
# Runs `mix test` as N partitions in parallel, one BEAM each.
#
# ExUnit runs a module's tests concurrently only when the module is
# `async: true`; the rest run one at a time, after every async module has
# finished, and they dominate the suite's wall time. Partitions split that
# serial phase N ways: ~60s against ~95s for a single run at N=4.
#
# Each partition gets its own database (`config/runtime.exs` appends
# MIX_TEST_PARTITION to every repo's name) and its own reverse-proxy ports.
#
# SCHEDULERS is per BEAM, and the default keeps PARTITIONS x SCHEDULERS near
# the machine's core count. Oversubscribing costs nothing in wall time (4x6
# and 4x3 both run in ~64s here) and makes tests that wait on a timeout miss
# it: at 4x6 on a 10-core machine, a different timing-sensitive test failed
# in most runs.
#
# It also sizes each BEAM's database pools, which all four share with a
# running dev server against Postgres' `max_connections` (200):
#
#   4 partitions x (Repo max_cases+4 = 10, Traffic 6, Search 2, Oban 4) = 88
set -euo pipefail

PARTITIONS="${PARTITIONS:-4}"
SCHEDULERS="${SCHEDULERS:-3}"
HTTP_PORT_BASE="${HTTP_PORT_BASE:-18080}"
TLS_PORT_BASE="${TLS_PORT_BASE:-18443}"
OUT_DIR="${OUT_DIR:-$(mktemp -d -t alternera_proxy_tests)}"

usage() {
  cat <<USAGE
Usage: $0 [mix test args...]

Runs the suite as \$PARTITIONS parallel BEAMs and prints one line per
partition. Exits non-zero if any partition did.

Environment:
  PARTITIONS      number of partitions (default 4)
  SCHEDULERS      BEAM schedulers per partition (default 3); see the header
  HTTP_PORT_BASE  reverse-proxy HTTP port of partition 1 (default 18080)
  TLS_PORT_BASE   reverse-proxy TLS port of partition 1 (default 18443)
  OUT_DIR         where per-partition output is written (default: a temp dir)

Any further arguments are passed to each \`mix test\`, so a filter applies
to every partition: $0 --only integration
USAGE
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi

mkdir -p "$OUT_DIR"

# Compile once, before the partitions start: N BEAMs compiling the same
# _build at once serialise on the build lock and one of them wins the wait.
MIX_ENV=test mix compile --quiet

# Create and migrate each partition's database, in turn for the same reason.
for i in $(seq 1 "$PARTITIONS"); do
  MIX_TEST_PARTITION="$i" MIX_ENV=test mix do ecto.create --quiet + ecto.migrate --quiet \
    + ash.setup --quiet >"$OUT_DIR/setup_$i.txt" 2>&1 ||
    { echo "partition $i: setup failed, see $OUT_DIR/setup_$i.txt"; exit 1; }
done

started=$(date +%s)
pids=()

for i in $(seq 1 "$PARTITIONS"); do
  (
    MIX_TEST_PARTITION="$i" \
      ELIXIR_ERL_OPTIONS="+S $SCHEDULERS +sbwt none +sbwtdcpu none +sbwtdio none" \
      ALTERNERA_REVERSE_PROXY_HTTP_PORT="$((HTTP_PORT_BASE + i * 10))" \
      ALTERNERA_REVERSE_PROXY_TLS_PORT="$((TLS_PORT_BASE + i * 10))" \
      mix test --no-compile --partitions "$PARTITIONS" "$@" \
      >"$OUT_DIR/partition_$i.txt" 2>&1
  ) &
  pids+=($!)
done

status=0
for i in $(seq 1 "$PARTITIONS"); do
  if ! wait "${pids[$((i - 1))]}"; then
    status=1
  fi
done

echo
for i in $(seq 1 "$PARTITIONS"); do
  printf 'partition %s: %s\n' "$i" \
    "$(grep -hE '^(Result|Finished)' "$OUT_DIR/partition_$i.txt" | tr '\n' ' ')"
done

echo
echo "wall clock: $(($(date +%s) - started))s   output: $OUT_DIR"

if [[ $status -ne 0 ]]; then
  echo
  echo "FAILED — failing partitions:"
  for i in $(seq 1 "$PARTITIONS"); do
    grep -hE "^\s+[0-9]+\) (test|property|doctest)" "$OUT_DIR/partition_$i.txt" || true
  done
fi

exit $status
