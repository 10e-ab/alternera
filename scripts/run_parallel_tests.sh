#!/usr/bin/env bash
# Runs the whole suite as N partitions in parallel, one BEAM each, through
# `mix test.changed --all` (Mix.Tasks.Test.Changed.Partitions).
#
# ExUnit runs a module's tests concurrently only when the module is
# `async: true`; the rest run one at a time, after every async module has
# finished. Partitions split both phases N ways.
#
# Files are dealt by how long each took when last run, longest first to the
# partition with the least time so far, and every run records the times
# again. `mix test --partitions` deals by a hash of the file name instead,
# which left one partition 25 s behind the fastest of four.
#
# Each partition gets its own database (`config/runtime.exs` appends
# MIX_TEST_PARTITION to every repo's name), its own reverse-proxy ports,
# and `+S 4` (`+S 3` below 16 cores; SCHEDULERS sets it) with the scheduler
# busy-wait flags. The database pools follow the schedulers and stay inside
# Postgres' `max_connections`, which a running dev server shares:
#
#   4 partitions x (Repo max_cases+4 = 12, Traffic 12, Search 2, Oban 4) = 120
#
# A run in another worktree may be using those databases; this one then
# takes a set of its own, `alternera_test_run2_<i>` and so on, and says so
# (Mix.Tasks.Test.Changed.Databases).
#
# Oversubscribing the cores makes tests that wait on a timeout miss it.
set -euo pipefail

PARTITIONS="${PARTITIONS:-4}"

usage() {
  cat <<USAGE
Usage: $0 [mix test args...]

Runs the suite as \$PARTITIONS parallel BEAMs, balanced by recorded time,
and prints one line per partition (all of a failing partition's output).
Exits non-zero if any partition failed.

Environment:
  PARTITIONS      number of partitions (default 4)
  SCHEDULERS      BEAM schedulers per partition (default 4, 3 below 16 cores)

Any further arguments are passed to each \`mix test\`, so a filter applies
to every partition: $0 --only integration (a filtered run records no times).
USAGE
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi

exec env MIX_ENV=test mix test.changed --all --parallel "$PARTITIONS" "$@"
