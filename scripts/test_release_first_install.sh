#!/usr/bin/env bash
# Walks the docker-compose.prod.yml first install on a release image against an
# empty database: bin/migrate, bin/seed (twice), then the app's web port.
#
#   docker build --build-arg OBSERVATORY_RUNNER=0 -t alternera_proxy:prod .
#   scripts/test_release_first_install.sh [image]
#
# Everything is throwaway: its own compose project, volumes and network, no
# published ports, and an env file of its own. The app runs on the project
# network instead of the host's, because host networking is what would need
# ports free on this machine. Removed again on exit.
set -euo pipefail

image="${1:-alternera_proxy:prod}"
project="alternera-first-install-$$"
work="$(mktemp -d)"
cd "$(dirname "$0")/.."

cat > "$work/env" <<ENV
POSTGRES_USER=postgres
POSTGRES_PASSWORD=$(openssl rand -hex 16)
POSTGRES_DB=alternera_proxy
SECRET_KEY_BASE=$(openssl rand -base64 48 | tr -d '\n')
LIVE_VIEW_SIGNING_SALT=$(openssl rand -base64 8)
TOKEN_SIGNING_SECRET=$(openssl rand -base64 48 | tr -d '\n')
CLOAK_KEY=$(openssl rand -base64 32)
PHX_HOST=localhost
ENV
# shellcheck disable=SC1091
. "$work/env"
echo "DATABASE_URL=ecto://postgres:$POSTGRES_PASSWORD@postgres/alternera_proxy" >> "$work/env"

cat > "$work/override.yml" <<YML
services:
  postgres:
    container_name: !reset null
    ports: !reset []
    env_file: !override ["$work/env"]
  app:
    build: !reset null
    image: $image
    container_name: !reset null
    network_mode: !reset null
    group_add: !reset []
    env_file: !override ["$work/env"]
YML

compose() {
  docker compose -p "$project" -f docker-compose.prod.yml -f "$work/override.yml" "$@"
}

cleanup() {
  compose down -v --remove-orphans >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

psql() {
  compose exec -T postgres psql -U postgres -d alternera_proxy -Atc "$1"
}

expect_clean_seed() {
  compose run --rm -T app /app/bin/seed 2>&1 | tee "$work/seed.log"
  if grep -E '\[error\]' "$work/seed.log"; then
    echo "FAIL: bin/seed logged an error" >&2
    exit 1
  fi
}

compose up -d --wait postgres

echo "== bin/migrate"
compose run --rm -T app /app/bin/migrate

echo "== bin/seed on an empty database"
expect_clean_seed

echo "== seeded rows"
[ "$(psql 'select count(*) from tenants')" = 1 ]
[ "$(psql 'select count(*) from tenant_certificates where active')" = 1 ]
[ "$(psql 'select count(*) from users where is_super_admin')" = 1 ]

echo "== the CA is on the storage volume"
compose run --rm -T app sh -c 'ls /app/priv/ssl/tenants/*/certificates/*/ca.pem'

echo "== bin/seed again changes nothing"
expect_clean_seed
[ "$(psql 'select count(*) from tenants')" = 1 ]
[ "$(psql 'select count(*) from tenant_certificates')" = 1 ]

echo "== the web port opens"
compose up -d --no-deps app
for _ in $(seq 1 60); do
  if compose exec -T app curl -fsS -o /dev/null http://127.0.0.1:4000/up 2>/dev/null; then
    echo "PASS: first install works on $image"
    exit 0
  fi
  sleep 2
done

compose logs --tail 50 app
echo "FAIL: the web port did not answer" >&2
exit 1
