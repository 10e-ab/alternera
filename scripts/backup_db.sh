#!/usr/bin/env bash
# Backup the AlterneraProxy database, excluding traffic/partition data.
#
# Traffic tables (http_exchanges, websocket_sessions, etc.) are partitioned
# and can contain millions of rows. This script backs up schema + non-traffic data
# so you can restore a working instance quickly.
#
# Usage:
#   ./scripts/backup_db.sh                    # backup to backups/
#   ./scripts/backup_db.sh /path/to/output    # backup to custom dir
#   PGHOST=remote ./scripts/backup_db.sh      # backup remote DB

set -euo pipefail

OUTPUT_DIR="${1:-backups}"
TIMESTAMP=$(date -u +%Y%m%d_%H%M%S)
DB_HOST="${PGHOST:-${DB_HOST:-localhost}}"
DB_PORT="${PGPORT:-${DB_PORT:-5432}}"
DB_USER="${PGUSER:-${DB_USER:-postgres}}"
DB_NAME="${PGDATABASE:-${DB_NAME:-alternera_proxy_dev}}"
DB_PASSWORD="${PGPASSWORD:-${DB_PASSWORD:-postgres}}"
CONTAINER="${PG_CONTAINER:-alternera_proxy_postgres}"

SCHEMA_FILE="backup_${TIMESTAMP}_schema.sql"
DATA_FILE="backup_${TIMESTAMP}_data.sql"

# Traffic tables to exclude from data dump (schema is still included)
TRAFFIC_TABLES=(
  http_exchanges
  websocket_sessions
  websocket_messages
  pipeline_executions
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

# 1. Full schema dump (includes partition definitions)
echo "Dumping schema..."
pg_dump_cmd --schema-only --no-owner --no-acl > "${OUTPUT_DIR}/${SCHEMA_FILE}"

SCHEMA_SIZE=$(wc -c < "${OUTPUT_DIR}/${SCHEMA_FILE}" | tr -d ' ')
echo "  ${SCHEMA_FILE} (${SCHEMA_SIZE} bytes)"

# 2. Data dump — exclude traffic tables and their partitions
EXCLUDE_FLAGS=""
for table in "${TRAFFIC_TABLES[@]}"; do
  EXCLUDE_FLAGS="${EXCLUDE_FLAGS} --exclude-table-data=${table}"
  EXCLUDE_FLAGS="${EXCLUDE_FLAGS} --exclude-table-data=${table}_*"
done

# Also exclude legacy tables, staging tables, and transient Oban data
EXCLUDE_FLAGS="${EXCLUDE_FLAGS} --exclude-table-data=*_legacy"
EXCLUDE_FLAGS="${EXCLUDE_FLAGS} --exclude-table-data=partition_staging_*"
EXCLUDE_FLAGS="${EXCLUDE_FLAGS} --exclude-table-data=oban_jobs"
EXCLUDE_FLAGS="${EXCLUDE_FLAGS} --exclude-table-data=oban_peers"

echo "Dumping data (excluding traffic tables)..."
# shellcheck disable=SC2086
pg_dump_cmd --data-only --no-owner --no-acl $EXCLUDE_FLAGS > "${OUTPUT_DIR}/${DATA_FILE}"

DATA_SIZE=$(wc -c < "${OUTPUT_DIR}/${DATA_FILE}" | tr -d ' ')
echo "  ${DATA_FILE} (${DATA_SIZE} bytes)"

echo ""
echo "Backup complete. To restore on a fresh database:"
echo "  createdb ${DB_NAME}"
echo "  psql -d ${DB_NAME} -f ${OUTPUT_DIR}/${SCHEMA_FILE}"
echo "  psql -d ${DB_NAME} -f ${OUTPUT_DIR}/${DATA_FILE}"
