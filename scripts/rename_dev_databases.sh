#!/usr/bin/env bash
# Rename the local databases made under the old product name: the default dev
# database `alternera_proxy_dev` becomes `alternera_dev`, the name
# config/dev.exs, config/test.exs and docker-compose.yml read since the rename
# to "Alternera" (docs/RENAME_DROP_PROXY.md). Run it once per machine, with
# every server and test run on those databases stopped: Postgres refuses to
# rename a database that has connections.
#
# Usage:
#   ./scripts/rename_dev_databases.sh                 # alternera_proxy_dev and alternera_proxy_test
#   ./scripts/rename_dev_databases.sh alternera_proxy_dev_place   # named databases only
#   PSQL="docker exec -i alternera_postgres psql" ./scripts/rename_dev_databases.sh
#
# Each name loses its `alternera_proxy` prefix for `alternera`. A database
# whose new name is already taken is left alone and reported. Nothing else
# changes: the migration 20261125211705_rename_drop_proxy rewrites the stored
# names inside a database on the next `mix ecto.migrate`.

set -euo pipefail

PSQL="${PSQL:-psql}"
DB_HOST="${PGHOST:-${DB_HOST:-localhost}}"
DB_PORT="${PGPORT:-${DB_PORT:-5432}}"
DB_USER="${PGUSER:-${DB_USER:-postgres}}"
export PGPASSWORD="${PGPASSWORD:-${DB_PASSWORD:-postgres}}"

old_prefix="alternera_proxy" # rename:keep (the old name is what this script looks for)
new_prefix="alternera"

if [ "$#" -gt 0 ]; then
  names=("$@")
else
  names=("${old_prefix}_dev" "${old_prefix}_test")
fi

run_sql() {
  # shellcheck disable=SC2086 # PSQL may be a command with arguments
  $PSQL -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -v ON_ERROR_STOP=1 -Atc "$1"
}

exists() {
  [ "$(run_sql "SELECT 1 FROM pg_database WHERE datname = '$1'")" = "1" ]
}

status=0

for old in "${names[@]}"; do
  case "$old" in
    "${old_prefix}"*) ;;
    *)
      echo "skip $old: it does not start with ${old_prefix}" >&2
      status=1
      continue
      ;;
  esac

  if ! [[ "$old" =~ ^[a-z0-9_]+$ ]]; then
    echo "skip $old: not a plain database name" >&2
    status=1
    continue
  fi

  new="${new_prefix}${old#"$old_prefix"}"

  if ! exists "$old"; then
    echo "skip $old: no such database"
    continue
  fi

  if exists "$new"; then
    echo "skip $old: $new already exists" >&2
    status=1
    continue
  fi

  connections="$(run_sql "SELECT count(*) FROM pg_stat_activity WHERE datname = '$old'")"
  if [ "$connections" != "0" ]; then
    echo "skip $old: $connections open connection(s); stop the servers and tests using it" >&2
    status=1
    continue
  fi

  run_sql "ALTER DATABASE \"$old\" RENAME TO \"$new\"" >/dev/null
  echo "renamed $old -> $new"
done

exit "$status"
