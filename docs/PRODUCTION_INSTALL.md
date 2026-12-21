# Installing with docker-compose.prod.yml

`docker-compose.prod.yml` runs the release image with PostgreSQL and Caddy. The
app uses the host's network. Postgres publishes on `127.0.0.1:5433`.

## `.env.prod`

Create `.env.prod` next to the compose file. It is git-ignored and holds the
secrets, so back it up: without `CLOAK_KEY` the encrypted columns cannot be read.

```bash
POSTGRES_USER=postgres
POSTGRES_PASSWORD=<a password>
POSTGRES_DB=alternera
DATABASE_URL=ecto://postgres:<the same password>@127.0.0.1:5433/alternera
SECRET_KEY_BASE=<openssl rand -base64 48>
LIVE_VIEW_SIGNING_SALT=<openssl rand -base64 8>
TOKEN_SIGNING_SECRET=<openssl rand -base64 48>
CLOAK_KEY=<openssl rand -base64 32>
PHX_HOST=<the name clients use for the web UI>
```

The release refuses to start without `DATABASE_URL`, `SECRET_KEY_BASE`,
`LIVE_VIEW_SIGNING_SALT`, `TOKEN_SIGNING_SECRET` or `CLOAK_KEY`, and that
includes `bin/migrate` and `bin/seed`. The password goes into a URL, so use
characters that need no escaping. For a database on another host, set
`DATABASE_SSL=true` (and `DATABASE_SSL_CACERTFILE` for a private CA) to connect
over TLS. The compose file sets `PHX_SERVER=true` for
the app service, so `.env.prod` does not need it. Any other way of running the
release, such as `bin/alternera_server start`, does: without it the node boots
and the web port never opens. `bin/server` sets it for you.

Resource packages (reference data such as currencies, behind the `resources`
licence feature) keep their records in the main database by default, in a
schema per package, with a pool of their own. To put them on another
PostgreSQL 18 database, set `RESOURCE_DATABASE_URL`; `bin/migrate` creates the
schemas there. The other settings are `RESOURCE_REPO_POOL_SIZE` (default 5),
`RESOURCE_REPO_SSL` (`true` for TLS, the certificate and host name checked
against the host's trusted CAs) with `RESOURCE_REPO_SSL_CACERTFILE` (a CA bundle
to check against instead); without them it follows `DATABASE_SSL`,
`RESOURCE_REPO_QUEUE_TARGET` (ms, default 1000) and `RESOURCE_REPO_TIMEOUT`
(ms, default 15000). The proxy deletes a tenant's resource records itself when
the tenant is deleted, and a daily sweep removes any whose tenant is gone, so
the two databases may also be backed up and restored apart.

The server encrypts its own secrets under `CLOAK_KEY`, but not the recorded
traffic: put the `postgres_data` volume, the volumes at `/app/priv` and
`/app/logs`, and every backup on encrypted storage, and keep `CLOAK_KEY` apart
from the backups. The app reaches PostgreSQL without TLS; the compose file
publishes it on `127.0.0.1` only, so keep it there. The user guide's
[Encrypting stored data](user/installing.md#encrypting-stored-data) has the
whole requirement.

The app runs on the host's network, so `deploy/app.env` sets
`WEB_BIND_ADDRESS=127.0.0.1` and the web UI is reachable only through Caddy on
443. A value in `.env.prod` overrides it; it must be a literal IP address, and a
blank value stops the boot. The same file sets `WEB_TRUSTED_PROXIES=127.0.0.1`,
because Caddy is then the peer of every web request: the app takes the client's
address from the `X-Forwarded-For` header Caddy sets. Without it every visitor
counts as `127.0.0.1`, and the sign-in throttle's limit per address (20 failed
sign-ins in 15 minutes) would block sign-in for everyone at once. If you
replace Caddy with a proxy on another address, set both variables in
`.env.prod` to match.

Until you add a site with a certificate of your own (`deploy/caddy.d/README.md`),
Caddy serves the UI under a certificate from its internal CA, issued on the
first handshake for a name. It asks the app first, and the app allows the
host's own IP addresses, `localhost` and `PHX_HOST`: a client that uses any
other name gets a failed handshake rather than a new certificate.

## First install

```bash
docker compose -f docker-compose.prod.yml build
```

The build makes the image from this checkout. Each release also publishes
it, for `linux/amd64` and `linux/arm64`, as
`ghcr.io/10e-ab/alternera:<version>` (and `latest`). To use that instead of
building, pull it and give it the name the compose file runs, then go on
with the next step:

```bash
docker pull ghcr.io/10e-ab/alternera:0.9.0
```

```bash
docker tag ghcr.io/10e-ab/alternera:0.9.0 alternera:prod
```

Check out the same release tag (`git checkout v0.9.0`), so that the compose
file and `deploy/` match the image.

```bash
docker compose -f docker-compose.prod.yml up -d postgres
```

```bash
docker compose -f docker-compose.prod.yml run --rm app /app/bin/migrate
```

```bash
docker compose -f docker-compose.prod.yml run --rm app /app/bin/seed
```

```bash
docker compose -f docker-compose.prod.yml up -d
```

`bin/seed` creates the default tenant with its partitions and its CA, the
initial admin user and a client that admits `127.0.0.1`, and no other
address, without credentials. Running it again changes
nothing that exists, and repairs a default tenant that has no CA.

Then open the web UI straight away: the first visitor sets the admin password
and so owns the installation.

## Every deploy

The app does not migrate on boot. Run `bin/migrate` on every deploy, before the
new image starts:

```bash
docker compose -f docker-compose.prod.yml build
```

(or pull the new release's image and tag it `alternera:prod`, as above)

```bash
docker compose -f docker-compose.prod.yml run --rm app /app/bin/migrate
```

```bash
docker compose -f docker-compose.prod.yml up -d
```

`bin/seed` is for the first install only.

## The WebAssembly host program

The image carries `alternera_wasm_host`, the program the JavaScript, Lua 5.4
and WebAssembly module steps run in by default, each guest in a pooled OS
process of its own. The node logs at start which runtime its steps use. To
run them inside the node instead (wasmex), set
`ALTERNERA_WASM_RUNTIME=wasmex` in `.env.prod`. With
`ALTERNERA_WASM_RUNTIME=port` a node whose program is missing or does not
start refuses to start; with the variable unset it falls back to wasmex and
logs a warning.
The `Dockerfile` downloads it from the WebAssembly framework's release
(`mix alternera.wasm_host --fetch`) and checks it against the SHA-256 the
package carries; the build needs to reach github.com for it.

`ALTERNERA_WASM_HOST_PATH` names another binary if you bring your own.

## Checking the install path

`scripts/test_release_first_install.sh` walks these steps on a built image
against an empty database, in a throwaway compose project of its own.
