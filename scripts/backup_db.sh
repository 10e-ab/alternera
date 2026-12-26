#!/usr/bin/env bash
# Backup the Alternera database, by default without the recorded traffic.
#
# The traffic tables (http_exchanges, websocket_messages, etc.) are partitioned
# and can hold many gigabytes. By default their rows are left out and only
# their schema is kept, which gives a small copy of the configuration. With
# --with-traffic their rows are included, for a full backup, in a single file.
#
# The files are plain text and hold secrets and personal data, with
# --with-traffic also recorded headers and bodies: only their owner can read
# them, and they are not encrypted.
#
# A dump locks the tables it reads against schema changes. While a long
# --with-traffic dump runs, creating or dropping a traffic partition waits, and
# recording into that table waits behind it: run it at a quiet time.
#
# Never included: the rows of oban_jobs and oban_peers (queued background jobs
# would run again after a restore), and the body files under BODY_STORAGE_DIR,
# which are not in the database. Copy those files too for a full backup.
#
# Usage:
#   ./scripts/backup_db.sh                    # backup to backups/
#   ./scripts/backup_db.sh /path/to/output    # backup to custom dir
#   ./scripts/backup_db.sh --with-traffic     # include all recorded traffic
#   PGHOST=remote ./scripts/backup_db.sh      # backup remote DB

set -euo pipefail
umask 077

usage() {
  echo "Usage: $0 [--with-traffic] [OUTPUT_DIR]"
  echo "  --with-traffic  include all recorded traffic (can be many gigabytes;"
  echo "                  run it at a quiet time, it can hold up recording)"
  echo "  OUTPUT_DIR      where the files go (default: backups)"
}

WITH_TRAFFIC=false
OUTPUT_DIR=""
for arg in "$@"; do
  case "$arg" in
    --with-traffic) WITH_TRAFFIC=true ;;
    -h | --help) usage; exit 0 ;;
    -*) echo "Unknown option: $arg" >&2; usage >&2; exit 2 ;;
    *)
      if [ -n "$OUTPUT_DIR" ]; then
        echo "More than one output directory: $OUTPUT_DIR, $arg" >&2
        usage >&2
        exit 2
      fi
      OUTPUT_DIR="$arg"
      ;;
  esac
done
OUTPUT_DIR="${OUTPUT_DIR:-backups}"

TIMESTAMP=$(date -u +%Y%m%d_%H%M%S)
DB_HOST="${PGHOST:-${DB_HOST:-localhost}}"
DB_PORT="${PGPORT:-${DB_PORT:-5432}}"
DB_USER="${PGUSER:-${DB_USER:-postgres}}"
DB_NAME="${PGDATABASE:-${DB_NAME:-alternera_dev}}"
DB_PASSWORD="${PGPASSWORD:-${DB_PASSWORD:-postgres}}"
CONTAINER="${PG_CONTAINER:-alternera_postgres}"

SCHEMA_FILE="backup_${TIMESTAMP}_schema.sql"
DATA_FILE="backup_${TIMESTAMP}_data.sql"
FULL_FILE="backup_${TIMESTAMP}_full.sql"

# The partitioned traffic tables (Alternera.Partition.Naming), left out with all
# their partitions unless --with-traffic is given.
TRAFFIC_TABLES=(
  http_exchanges
  websocket_sessions
  websocket_messages
  pipeline_executions
  pipeline_test_runs
  pipeline_test_results
  test_executions
  passthrough_stats
  certificate_errors
  performance_metric_snapshots
  inbound_connections
  outbound_connections
)

mkdir -p "$OUTPUT_DIR"

echo "Backing up ${DB_NAME}@${DB_HOST}:${DB_PORT}"

# pg_dump refuses a server newer than itself, so prefer a local one (PATH,
# then Homebrew's keg-only postgresql@18) and fall back to the one in the
# Postgres container when no local client is installed.
LOCAL_PG_DUMP=$(command -v pg_dump || true)
if [ -z "$LOCAL_PG_DUMP" ] && [ -x /opt/homebrew/opt/postgresql@18/bin/pg_dump ]; then
  LOCAL_PG_DUMP=/opt/homebrew/opt/postgresql@18/bin/pg_dump
fi

pg_dump_cmd() {
  if [ -n "$LOCAL_PG_DUMP" ]; then
    PGPASSWORD="$DB_PASSWORD" "$LOCAL_PG_DUMP" \
      -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" "$@"
  else
    docker exec -e PGPASSWORD="$DB_PASSWORD" "$CONTAINER" \
      pg_dump -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" "$@"
  fi
}

file_size() {
  wc -c < "$1" | tr -d ' '
}

# Queued background jobs are left out of every backup.
EXCLUDE_FLAGS=(
  --exclude-table-data=oban_jobs
  --exclude-table-data=oban_peers
)

# With traffic: schema and data in one dump, so in one snapshot. In two, a
# partition created between them would have rows but no table to restore into.
if [ "$WITH_TRAFFIC" = true ]; then
  echo "Dumping schema and data (with all recorded traffic)..."
  pg_dump_cmd --no-owner --no-acl "${EXCLUDE_FLAGS[@]}" > "${OUTPUT_DIR}/${FULL_FILE}"
  echo "  ${FULL_FILE} ($(file_size "${OUTPUT_DIR}/${FULL_FILE}") bytes)"

  echo ""
  echo "Backup complete. To restore on a fresh database:"
  echo "  createdb ${DB_NAME}"
  echo "  psql -d ${DB_NAME} -f ${OUTPUT_DIR}/${FULL_FILE}"
  echo "Bodies stored as files (BODY_STORAGE_DIR) are not in it: copy them too."
  exit 0
fi

# 1. Full schema dump (includes partition definitions)
echo "Dumping schema..."
pg_dump_cmd --schema-only --no-owner --no-acl > "${OUTPUT_DIR}/${SCHEMA_FILE}"
echo "  ${SCHEMA_FILE} ($(file_size "${OUTPUT_DIR}/${SCHEMA_FILE}") bytes)"

# 2. Data dump, without the traffic tables and their partitions. By parent, not
# by name: most partitions have a shorter prefix than their table
# (ws_messages_... under websocket_messages). Needs pg_dump 16 or newer.
for table in "${TRAFFIC_TABLES[@]}"; do
  EXCLUDE_FLAGS+=("--exclude-table-data-and-children=${table}")
done

# Traffic that no parent leads to: partitions that were detached, rows the
# partition worker is moving, tables from before the partitioning, and the
# response diffs of suggested test updates.
EXCLUDE_FLAGS+=(
  "--exclude-table-data=*_tenant_[0-9a-f]{8}(_*)?"
  "--exclude-table-data=partition_staging_*"
  "--exclude-table-data=*_legacy"
  --exclude-table-data=proxy_requests
  --exclude-table-data=proxy_responses
  --exclude-table-data=test_update_candidates
)

echo "Dumping data (without recorded traffic)..."
pg_dump_cmd --data-only --no-owner --no-acl "${EXCLUDE_FLAGS[@]}" > "${OUTPUT_DIR}/${DATA_FILE}"
echo "  ${DATA_FILE} ($(file_size "${OUTPUT_DIR}/${DATA_FILE}") bytes)"

echo ""
echo "Backup complete. To restore on a fresh database:"
echo "  createdb ${DB_NAME}"
echo "  psql -d ${DB_NAME} -f ${OUTPUT_DIR}/${SCHEMA_FILE}"
echo "  psql -d ${DB_NAME} -f ${OUTPUT_DIR}/${DATA_FILE}"
