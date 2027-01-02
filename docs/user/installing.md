---
title: Installing and starting
section: Installation administration
order: 39
summary: What an installation needs, the environment it reads, the ports it opens, and the first start up to the sign-in page.
verified: "0.9.0"
---

This page takes an operator from nothing to the sign-in page: what the
server needs, the ways the repository supports running it, the
environment variables it reads, the ports it listens on, and what the
first start creates. [Getting started](getting-started.md) takes over
from there.

## What you need

- **PostgreSQL 18 or later.** The traffic tables are partitioned on the
  database's own `uuidv7()`, so an older server does not work. The shipped
  compose files run `postgres:18-alpine` with
  `max_locks_per_transaction=512`, raised because partition maintenance
  touches many tables in one transaction.
- **The server**, as a release image or built from source. Building needs
  Elixir 1.19 or later with Erlang/OTP; the images and CI are pinned to
  Elixir 1.20.5 on OTP 29, and only that pair is tested.
- **Disk the server can write.** Certificates, large recorded bodies and
  the rotated log files go to `priv/` and `logs/` under the working
  directory unless you move them (see [Storage](#storage)). That disk, the
  database's storage and the backups must be encrypted (see
  [Encrypting stored data](#encrypting-stored-data)).

There is no other service to run: background jobs, caches and the
recording buffers live in the server and the database.

## Ways to run it

The repository supports three, and nothing else is packaged: there is no
operating-system package, no service unit and no orchestrator manifest.

| Way | What it is | Where it is described |
|---|---|---|
| `docker-compose.prod.yml` | The release image, PostgreSQL and a web server that terminates TLS for the web UI (`deploy/Caddyfile`) | `docs/PRODUCTION_INSTALL.md` in the repository, and [below](#installing-with-the-production-compose-file) |
| The release by itself | The image `ghcr.io/10e-ab/alternera:<version>` (built for `linux/amd64` and `linux/arm64`), or `mix release` from a checkout, against a database you provide | [The release by itself](#the-release-by-itself) |
| A source checkout | `mix phx.server` in the development environment, or `docker-compose.yml`, which runs the same from `Dockerfile.dev` | [From a source checkout](#from-a-source-checkout) |

The development environment is for trying the product and working on it:
its web port binds every interface with origin checking off, and without
`CLOAK_KEY` it encrypts stored secrets under a key that is in the
repository. Run a release for anything others can reach.

## Environment variables

A release reads its configuration from the environment at start. Five
variables are required; the release refuses to start without any of
them, and that includes `bin/migrate` and `bin/seed`.

| Variable | What it is | How to make one |
|---|---|---|
| `DATABASE_URL` | The database, as `ecto://USER:PASS@HOST/DATABASE`. The password is part of a URL, so use characters that need no escaping | — |
| `SECRET_KEY_BASE` | Signs and encrypts the session cookie | `openssl rand -base64 48` |
| `LIVE_VIEW_SIGNING_SALT` | Signs the live connection of the web UI | `openssl rand -base64 8` |
| `TOKEN_SIGNING_SECRET` | Signs every sign-in, API bearer, password-reset and confirmation token. An empty value, or a placeholder from an example file (`generate_with_…`, `change_me…`), stops the start; one under 32 bytes starts, with a warning in the log and an installation notification | `openssl rand -base64 48` |
| `CLOAK_KEY` | Encrypts the secrets stored in the database. A Base64-encoded 32-byte key | `openssl rand -base64 32` |

Keep a copy of `CLOAK_KEY` away from the server, and
[apart from the backups](#encrypting-stored-data). It must be the same at every
start: a value encrypted under another key cannot be read again.
Changing it is a procedure of its own (`CLOAK_TAG`, `RETIRED_CLOAK_KEY`
and `RETIRED_CLOAK_TAG`, in `docs/CLOAK_KEY_MIGRATION_RUNBOOK.md`), never
an edit in place. The hashes of clients' API keys, and of their client IDs
and secrets, are made with it too: if it is lost, every one of them has to
be made or entered again. Changing `TOKEN_SIGNING_SECRET` signs every user out.

`PHX_SERVER=true` is needed as well, unless the release is started with
`bin/server`, which sets it. Without it the node starts and the web port
never opens. `docker-compose.prod.yml` sets it for you.

The optional ones an installation most often sets:

| Variable | Default | What it does |
|---|---|---|
| `PHX_HOST` | `example.com` | The host name browsers use for the web UI. The release builds its own links as `https://<PHX_HOST>` |
| `PORT` | `4000` | The web UI and API port |
| `WEB_BIND_ADDRESS` | every interface, IPv4 and IPv6 | The address the web port binds; a literal IP address, and a value that does not parse stops the start |
| `WEB_TRUSTED_PROXIES` | unset | Addresses or CIDR blocks, comma-separated, of the HTTP proxies in front of the web port. Only a request from one of them has its client address read from `X-Forwarded-For` |
| `ALTERNERA_PROXY_PORT` | `8888` | The forward proxy port |
| `ALTERNERA_REVERSE_PROXY_ENABLED` | off | `true` opens the two reverse proxy listeners |
| `ALTERNERA_REVERSE_PROXY_TLS_PORT`, `ALTERNERA_REVERSE_PROXY_HTTP_PORT` | `8443`, `8080` | Their ports |
| `PROXY_PROTOCOL_ENABLED` | off | `true` takes a client's address on the forward proxy port from the PROXY protocol header of a load balancer (see [Running more than one instance](#running-more-than-one-instance)) |
| `ALTERNERA_REVERSE_PROXY_PROXY_PROTOCOL` | off | `true` does the same on the two reverse proxy ports. `PROXY_PROTOCOL_ENABLED` does not cover them |
| `SECURE_INGRESS_CERTFILE`, `SECURE_INGRESS_KEYFILE` | unset | The certificate and key for TLS to the forward proxy port; without them the server generates a self-signed one for `SECURE_INGRESS_HOSTNAMES` (default `localhost`) |
| `SECURE_INGRESS_PLAINTEXT` | `allow` | `deny` refuses unencrypted connections to the forward proxy port |
| `POOL_SIZE`, `TRAFFIC_POOL_SIZE`, `SEARCH_POOL_SIZE`, `OBAN_POOL_SIZE` | `10`, `20`, `3`, `10` | Database connections per pool. One instance opens their sum; size the database's `max_connections` for it |
| `EXCHANGE_BUFFER_BATCH_SIZE` | `500` | The most recorded requests one database insert saves, 1 to 800; a value outside that stops the start |
| `ECTO_IPV6` | off | `true` or `1` reaches the database over IPv6 |
| `DATABASE_SSL` | off | `true` or `1` connects to the database over TLS, and checks the server's certificate and host name against the host's trusted CAs (see [Encrypting stored data](#encrypting-stored-data)) |
| `DATABASE_SSL_CACERTFILE` | unset | With `DATABASE_SSL`, a CA bundle to check the server's certificate against instead, for a database whose certificate a private CA signed |
| `HEALTH_CHECK_TOKEN` | unset | The bearer token `GET /health` asks for; unset, it rejects every request |
| `SSRF_CONNECT_ALLOWLIST` | empty | Hosts the proxy may reach on loopback and private addresses, comma-separated; each entry is `host` or `host:port`, with `@forward`, `@reverse` or `@both` appended to say which door it applies to (a reverse site's upstream alone when none is named). A release blocks those addresses otherwise |
| `ALTERNERA_PRO` | unset | `true` makes the installation licensable (see [Editions](#editions)) |
| `ALTERNERA_MAIL_DOMAIN` | unset | The domain of the addresses systems and requests receive mail at (see [Receiving mail](#receiving-mail)); unset shows no address |
| `ALTERNERA_MAIL_INBOUND_SECRET` | unset | The secret a mail server sends in the `Alternera-Mail-Secret` header to hand a mail on; unset refuses every mail |
| `LOG_DIR` | `logs` | Where the rotated log files go |

Every other variable (timeouts, connection limits, retention defaults,
the WebAssembly runtime) has a working default; `config/runtime.exs` in
the repository is the complete list, with a comment on each.

## Ports

| Port | Variable | What listens |
|---|---|---|
| `4000` | `PORT` | The web UI, the JSON API, the MCP endpoint, `/health` and `/up`. Plain HTTP |
| `8888` | `ALTERNERA_PROXY_PORT` | The forward proxy, on every IPv4 interface. Plain connections and TLS ones share the port: the first byte of a connection decides ([TLS to the proxy](connecting-clients.md#tls-to-the-proxy)) |
| `8443` | `ALTERNERA_REVERSE_PROXY_TLS_PORT` | The reverse proxy's TLS listener. Closed unless `ALTERNERA_REVERSE_PROXY_ENABLED=true` |
| `8080` | `ALTERNERA_REVERSE_PROXY_HTTP_PORT` | The reverse proxy's plain listener. Closed likewise |

There is no separate port for the secure forward proxy. The reverse
listeners open only at start; see
[publishing the first site](reverse-proxy.md#publishing-the-first-site).

The web port speaks plain HTTP, and a release expects TLS in front of
it. It redirects a plain request to HTTPS and sends HSTS, trusting
`X-Forwarded-Proto` from the proxy in front, and it marks the session
cookie for TLS only. Two things are exempt from the redirect: a request
whose host is `localhost` or `127.0.0.1`, and the path `/up`. So a
release answers a browser on `http://localhost:4000`, and under any
other name it needs a TLS-terminating proxy that sets
`X-Forwarded-Proto`.

A single instance also keeps Erlang distribution on `127.0.0.1` only, so
that `bin/alternera_server rpc` and `remote` reach the running node from
the same machine and nothing else does.

## Storage

Paths are relative to the working directory unless set otherwise:

| Variable | Default | What is there |
|---|---|---|
| `CA_CERT_FILE` | `priv/ssl/ca-cert.pem` | Only its directory is used: tenant CAs, the certificates minted for intercepted hosts and the endpoint certificate are written under it. No file is written at the path itself |
| `SSL_CERTS_DIR` | `priv/ssl/certs` | Reverse proxy server certificates and keys, in its `reverse/` subdirectory |
| `BODY_STORAGE_DIR` | `priv/body_storage` | Recorded bodies too large to keep in the database row |
| `ALTERNERA_RECORDING_SPOOL_DIR` | `recording_spool` beside `BODY_STORAGE_DIR` | Recordings waiting for the database, in [Database offline mode](database-offline-mode.md) |
| `MCP_EXPORT_DIR` | `priv/mcp_exports` | Files the MCP tools save |
| `ASSISTANT_DIR` | `priv/assistant` | The assistant's working files |

What a tenant may store is limited, so that one tenant cannot fill the
disk. A super admin can give a tenant other limits on its
[**Storage** page](storage-and-retention.md#storage-limits). Sizes are in
bytes, and `0` is no limit:

| Variable | Default | What it limits |
|---|---|---|
| `ALTERNERA_STORAGE_RECORDED_FILES_MAX_BYTES` | 53687091200 (50 GB) | A tenant's body files, recorded and mocks' |
| `ALTERNERA_STORAGE_DOCUMENTS_MAX_BYTES` | 5368709120 (5 GB) | A tenant's uploaded documents |
| `ALTERNERA_STORAGE_SIMULATION_COPIES_MAX_BYTES` | 5368709120 (5 GB) | A tenant's recorded windows kept for simulations |
| `ALTERNERA_STORAGE_DOCUMENTS_PER_SUBJECT` | 200 | Files on one request, system or person |
| `ALTERNERA_STORAGE_MIN_FREE_DISK_BYTES` | 5368709120 (5 GB) | Disk space kept free: below it, large bodies are cut short in every tenant |

A tenant that already stores more than a limit when you upgrade keeps what
it has, and its new large bodies are cut short until it is below.

Tenant CAs and reverse proxy server certificates are stored in the
database and written out from it when needed; stored body files exist
only on disk. `docker-compose.prod.yml` mounts one volume at `/app/priv`
and one at `/app/logs` and starts the release from `/app`, which is why
it does not use `bin/server`: that script changes into `bin/` first, and
the relative paths would follow it. If you start the release another
way, either start it from the directory that holds `priv/` or set the
variables to absolute paths.

## Encrypting stored data

The server encrypts its own secrets before it stores them: private keys,
signing keys, stored credentials, tokens and secret variables are written
to the database with AES-256-GCM under `CLOAK_KEY`. Recorded traffic is not
encrypted by the server. Headers and bodies are stored as recorded,
after redaction, in the database rows and in the body files under
`BODY_STORAGE_DIR`; the log files under `logs/` hold request details
such as hosts and paths. Encrypting that data at rest is a requirement
on the installation:

- **Put the database's data directory, `BODY_STORAGE_DIR` and `logs/` on
  encrypted storage**: an encrypted volume or full-disk encryption on the
  host, or a managed database whose storage is encrypted. With the
  production compose file that means the disk that holds the
  `postgres_data` volume and the two volumes mounted at `/app/priv` and
  `/app/logs`.
- **Encrypt backups and dumps on their own.** `pg_dump` writes plain text,
  and a copied body file is the body as recorded, whatever the disk they
  came from.
- **Keep `CLOAK_KEY` apart from the backups**, so that a stolen backup
  does not carry the key to its own secrets. With
  [Database offline mode](database-offline-mode.md) on, each node also has
  files encrypted with it in `ALTERNERA_RECORDING_SPOOL_DIR`: a copy of that
  directory is a backup in this sense too.
- **Limit who can query the database.** Storage encryption protects
  against a stolen disk or snapshot; anyone who can connect to the
  database reads the recordings in plain text.

The server connects to the database **without TLS** unless
`DATABASE_SSL` is `true`. With it, every connection to the database is
encrypted, and the server checks the database's certificate and host name
before it sends anything: against the host's trusted CAs, or against the
bundle `DATABASE_SSL_CACERTFILE` names. The database must have TLS turned
on (`ssl = on` in PostgreSQL), or the server cannot connect. Turn it on
whenever the connection leaves the host, including for
[several instances](#running-more-than-one-instance) on separate hosts.
TLS costs a handshake of a few milliseconds when a connection opens, and
CPU on both sides for every query: in a benchmark of small queries on
one host, a quarter fewer queries per connection and about 20 µs more
server CPU each. The proxy's own traffic hardly feels it, because the
connections stay open in pools and recordings are written in batches: a
load test with recording found no difference in throughput. Pages that
read a lot, such as searches and reports, feel it more. On a single host
the production compose file reaches PostgreSQL over the loopback, where
TLS is not needed. The resource packages' database follows the same
setting unless it has one of its own (`RESOURCE_REPO_SSL`).

Less is stored when less is recorded: **Data redaction** on a tenant's
[**Privacy**](app:/tenants/{tenant}?tenants_tab=privacy) settings removes
values before they are stored, and
[retention](storage-and-retention.md#retention-policies) decides how long
the rest is kept.

## Installing with the production compose file

`docker-compose.prod.yml` runs three services: PostgreSQL, published on
`127.0.0.1:5433`; the app, on the host's network so that the proxy sees
each client's real address; and a web server on ports 80 and 443 that
terminates TLS for the web UI with a self-signed certificate until you
give it a real one (`deploy/caddy.d/`). The self-signed certificate is
issued for the server's own IP addresses, `localhost` and `PHX_HOST`; a
browser that uses any other name gets a failed TLS handshake until the
name has a site of its own in `deploy/caddy.d/`. `deploy/app.env` sets
`WEB_BIND_ADDRESS=127.0.0.1`, so port 4000 is reachable only through
that web server, while the proxy port is open on every interface. It
also sets `WEB_TRUSTED_PROXIES=127.0.0.1`: the web server is the peer of
every request, and with it named the app reads each visitor's own
address from `X-Forwarded-For`, so that the limit on failed sign-ins
per address counts visitors apart.

Create `.env.prod` next to the compose file. It is not in version
control and holds the secrets, so back it up:

```bash
POSTGRES_USER=postgres
POSTGRES_PASSWORD=<a password>
POSTGRES_DB=alternera
DATABASE_URL=ecto://postgres:<the same password>@127.0.0.1:5433/alternera
SECRET_KEY_BASE=<openssl rand -base64 48>
LIVE_VIEW_SIGNING_SALT=<openssl rand -base64 8>
TOKEN_SIGNING_SECRET=<openssl rand -base64 48>
CLOAK_KEY=<openssl rand -base64 32>
PHX_HOST=proxy.example.com
```

Build the image from the checkout, or pull the published one and give it
the name the compose file runs. With a pulled image, check out the same
release tag so that the compose file and `deploy/` match it.

```bash
docker compose -f docker-compose.prod.yml build
```

```bash
docker pull ghcr.io/10e-ab/alternera:0.9.0
docker tag ghcr.io/10e-ab/alternera:0.9.0 alternera:prod
```

Then start the database, migrate, seed and start everything:

```bash
docker compose -f docker-compose.prod.yml up -d postgres
docker compose -f docker-compose.prod.yml run --rm app /app/bin/migrate
docker compose -f docker-compose.prod.yml run --rm app /app/bin/seed
docker compose -f docker-compose.prod.yml up -d
```

Open the web UI straight away and finish
[the first start](#the-first-start): until someone does, the first
visitor owns the installation.

### The release by itself

The image's own command is `/app/bin/server`. Anywhere else than the
compose file you provide the database, the five required variables, TLS
in front of the web port and the storage paths above. The order is the
same: `bin/migrate`, then `bin/seed` once, then start. The repository
ships no manifest or unit file for this; the supervision, the volumes
and the TLS proxy are yours to arrange.

### From a source checkout

```bash
cp .env.example .env
docker compose up -d postgres
mix setup
mix phx.server
```

`mix setup` fetches dependencies, creates and migrates the database,
builds the assets and runs the seeds. The development environment
generates its own signing secrets into `.dev_secrets/` when the
variables are unset, and reads the database from `DB_HOST`, `DB_PORT`,
`DB_USER`, `DB_PASSWORD` and `DB_NAME` instead of `DATABASE_URL`.
`docker compose up -d --build` runs the same inside a container, and its
entrypoint migrates and seeds at every start. The web UI is then at
`http://localhost:4000`.

## The first start

The server does not migrate or seed when it starts. Both are separate
commands of the release, and the development paths above are the only
ones that run them for you.

`bin/migrate` creates or updates the schema. `bin/seed` then fills an
empty installation, and without it there is no account to sign in with
and no setup page. It creates:

- the tenant **Default Organization**, with its partitions and its own
  CA for intercepted HTTPS;
- one account, a super admin with the email `admin@example.com`, a member
  of that tenant as administrator. It has no usable password: the seeds
  set a random one that is never printed;
- one client, **Localhost Client**, identified by address alone
  and admitting `127.0.0.1`. It is what lets `curl` on
  the server's own machine use the proxy with no credentials.

Running the seeds again changes nothing that exists: the account is
created only when there are no users, the client only when there are
no clients, and a default tenant that lacks a CA or partitions is
repaired.

The development setup's seeds (`mix run priv/repo/seeds.exs`, which the
development container runs at every start) also admit `172.18.0.1`, a
container bridge's gateway address, for a client that reaches the proxy
from the host through that bridge. A release's `bin/seed` does not:
where the proxy port is reachable through such a bridge, every client
behind it arrives from that address and would be admitted. An
installation seeded by an earlier version has the address; remove it,
or the whole client, on the tenant's
[**Clients**](app:/tenants/{tenant}?tenants_tab=clients) section; see
[allowing a client by IP address](members-and-clients.md#allowing-a-client-by-ip-address).

Now open the web UI. While the seeded account is unclaimed, the sign-in
page redirects to **First-run setup** at `/setup`, which asks for:

- **License key**, optional, and shown only when the installation was
  started with `ALTERNERA_PRO=true`. It is verified as you paste it and
  stored when you finish;
- the login: a read-only **Username** of `admin`, or, once a key that
  includes several users is pasted, **Email (your login)**, prefilled
  with the seeded address for you to replace;
- **Administrator password** and **Confirm password**.

**Set password and finish setup** claims the installation and returns to
the sign-in page. The claim works once and is logged with the client's
address. Do it before the web port is reachable from a network, since
whoever opens the page first sets the password. From here,
[Getting started](getting-started.md#sign-in) continues with signing in
and the first request, and a lost admin password is reset from the
server console
([resetting the admin password](getting-started.md#resetting-the-admin-password)).

## Editions

The same build runs as either edition, decided at start. Without
`ALTERNERA_PRO=true` it is the Free edition: one user who signs in as
`admin`, one tenant, no place to enter a licence key, a stored key
ignored, and the gated pages and sections left out of this guide. With
it the installation is licensable: the setup page and the Admin page
take a key, and the key, stored in the database and verified at start,
is what opens the gates. The variable licenses nothing by itself, and no
environment variable carries a key. A few features are on in both
editions, TLS to the forward proxy port among them.
[Licensed features](reference-licensing.md) lists every gate, and the
key's states are described under
[the licence key](admin-users-and-tenants.md#the-licence-key).

## Receiving mail

A system's and a request's conversation can receive mail
([Conversation and documents](conversation.md#mail-forwarded-to-alternera)).
Their addresses are `<system key>.<tenant slug>@<domain>` and
`req-<eight hex digits>.<tenant slug>@<domain>`, under
`ALTERNERA_MAIL_DOMAIN`. Point the domain's mail at a mail server that hands
each message on, as it was received, to `POST /api/mail/inbound` with three
headers:

| Header | Value |
|---|---|
| `Alternera-Mail-Secret` | The value of `ALTERNERA_MAIL_INBOUND_SECRET` |
| `Alternera-Mail-Recipient` | The address the server took the mail for: the envelope recipient (`RCPT TO`), not the message's `To:` line. Several are separated by commas, or sent as several headers |
| `Alternera-Mail-Dmarc` | The server's DMARC verdict on the message: `pass`, or anything else |

All three are required. A message's own `To:` and `From:` lines are written
by whoever sent it, so only the mail server can say where a mail was sent
and whether its sender is real. Only a verdict of `pass` is taken: a domain
that publishes no DMARC policy gives `none`, and its mail is refused.

Most mail servers can pipe a message to a command. The mail server needs a
DMARC check that runs before it (most mail filters have one), and passes
its verdict and the envelope recipient on:

```bash
curl --fail --data-binary @- \
  -H "Content-Type: message/rfc822" \
  -H "Alternera-Mail-Secret: $MAIL_SECRET" \
  -H "Alternera-Mail-Recipient: $RECIPIENT" \
  -H "Alternera-Mail-Dmarc: $DMARC_VERDICT" \
  https://alternera.example.com/api/mail/inbound
```

Take the verdict from the filter itself. When you read it from an
`Authentication-Results` header of the message, use only the one your own
server added, and have the server remove any that arrive with its name: a
sender can write that header too.

The endpoint answers 202 when the mail was added; 422 when it was refused:
DMARC did not pass, no recipient names anything here, the mail does not
name exactly one sender, it is an automatic reply, or it cannot be read;
429 when the sender or the conversation has reached its hourly limit, so
have the mail server keep the mail and hand it on again later;
400 when a header is missing; 401 on a wrong secret and 503 when no secret
is set. The log has a warning with the reason for each refusal.

## Health endpoints

`GET /up` is the probe for a load balancer: unauthenticated, cheap, and
the one path a release serves over plain HTTP under any host name. It
answers `200` while the forward proxy listener is accepting and `503`
when the listener is gone or the node is shutting down; it does not
query the database. `GET /health` is the deep check for a monitoring
system. It needs `HEALTH_CHECK_TOKEN` set and sent as
`Authorization: Bearer <token>`, and answers `401` otherwise. What it
checks and how to read its answer is under
[health checks](system-notifications.md#health-checks).

When a load balancer polls `/up`, set
`ALTERNERA_SHUTDOWN_DRAIN_HOLD_SECONDS` (default `0`) to a few of its
check intervals. On a stop signal the node then answers `503` for that
long while still serving, so the balancer stops sending it connections
before they would be refused. In-flight proxy connections then get
`ALTERNERA_SHUTDOWN_DRAIN_SECONDS` (default `10`) to finish. The
container's stop grace period must exceed the two together plus 5
seconds, or the node is killed mid-drain.

## Running more than one instance

Several instances can share one database. Each needs the same secrets
and, set per instance:

- `DNS_CLUSTER_QUERY`: a DNS name that resolves to every instance. The
  nodes find each other through it and connect, which is what carries
  the live views' traffic rows from the instance that served a request
  to the one a browser is connected to.
- `RELEASE_DISTRIBUTION=name` and a shared `RELEASE_COOKIE`, a long
  random value (`openssl rand -hex 32`) kept as secret as the database
  password: a node that holds it can run any code on the others. The
  release names the node by the IPv4 address of this host that the query
  returns, and refuses to start when the query returns none of them, or
  when `RELEASE_COOKIE` is not set. Set `RELEASE_NODE` yourself to choose
  the name; a node with `RELEASE_NODE` or `RELEASE_DISTRIBUTION` set
  always needs `RELEASE_COOKIE` to start, unless
  `RELEASE_DISTRIBUTION=none`. A single instance sets none of these: it
  is reachable from its own host only, under a cookie it makes on its
  first start and keeps in `priv/release_cookie`.
- `INSTANCE_ID`: a name that stays the same across restarts of the same
  instance, so that a restarted instance closes the connection rows its
  previous run left open.

### Load nodes for simulations

A simulation's requests are sent by the instance that runs it, which then
shares its processor with the traffic it is testing. To send from other
machines, start more copies of the same image with
`ALTERNERA_NODE_ROLE=load`, and with the settings above: the same
database and secrets, `DNS_CLUSTER_QUERY`, `RELEASE_DISTRIBUTION=name`,
the shared `RELEASE_COOKIE` and an `INSTANCE_ID` of its own. A load node
joins the cluster and does nothing but send the requests of simulation
runs. It listens at no proxy port, runs no scheduled pipelines or
background jobs, and takes no share of the synchronized stores.

- Keep load nodes out of the load balancer in front of the instances:
  they answer `/up` but serve no traffic.
- A load node connects to the instance that runs the simulation at the
  address in that instance's node name, on its proxy ports. Those ports
  must be open between the two on the private network. Nothing between
  them may translate addresses: the run's login is good only from the load
  nodes' own addresses.
- The run's login crosses that network unencrypted, like the requests
  themselves. Somebody who reads it there, and can also send from a load
  node's address, can send requests as part of that run until it ends:
  the simulation's rules decide what answers them, and any other request
  is refused.
- A load node can do everything an instance can. Run it only on machines
  you trust, on the same private network, with the same version.

A load balancer hides the clients' addresses. The proxy then takes
all of them for one client: they share the 1,000 connections an instance
accepts from one address (`ALTERNERA_MAX_CONNECTIONS_PER_IP`, the forward
and the reverse ports counted together), one client's failed sign-ins block
the others, every recording names the balancer, and no client can sign in by
its address. Each port has its own way to get the addresses back:

| Port | What to set | What the balancer does |
|---|---|---|
| Forward proxy, `8888` | `PROXY_PROTOCOL_ENABLED=true` | Passes TCP through and sends a PROXY protocol v1 header (`send-proxy` in HAProxy) |
| Reverse proxy, `8443` and `8080` | `ALTERNERA_REVERSE_PROXY_PROXY_PROTOCOL=true` | The same, on both ports. TLS still ends at the proxy |
| Web, `4000` | `WEB_TRUSTED_PROXIES` naming the balancer | Sends `X-Forwarded-For` |

Turn on a PROXY protocol setting only when nothing but the balancer can
reach the ports it covers. The proxy believes the header from whoever sends
it, so a client that reaches the port directly could claim any address,
that of a client that signs in by address included. Version 2 of the
protocol (`send-proxy-v2`) is not read. Set up the balancer before or
together with the setting: with the setting off, a connection that starts
with the header is refused.

`deploy/ha-example/` in the repository is a runnable demonstration of
this on one machine: two instances behind a load balancer, against a
development database. It is an example to read, not an installation to
copy. The repository does not say how the storage directories are to be
shared between instances on separate hosts; plan that yourself, on
encrypted storage, and keep the database connection on a private network
(see [Encrypting stored data](#encrypting-stored-data)). How
health findings read with several instances is under
[several instances](system-notifications.md#several-instances).

## Upgrading

The server does not migrate at start, so every deploy runs the
migrations before the new version starts. With the compose file:

```bash
docker compose -f docker-compose.prod.yml build
docker compose -f docker-compose.prod.yml run --rm app /app/bin/migrate
docker compose -f docker-compose.prod.yml up -d
```

Pull and tag the new release's image instead of building, if that is how
you installed. `bin/seed` is for the first install only, though running
it again does no harm. The repository ships no downgrade procedure:
take a database backup before `bin/migrate` if you need a way back.

With several instances, start the new version on all of them at once
when you upgrade from one that stored client keys without `CLOAK_KEY`. The
new version changes how the hashes of clients' API keys, client IDs and
secrets are stored as it starts, and an instance that still runs the old
version then refuses those clients.

## Where to go next

- [Getting started](getting-started.md): sign in, send the first request
  and watch it arrive on the
  [**HTTP**](app:/monitor?monitor_tab=http) tab of the monitor.
- [Connecting clients](connecting-clients.md): point tools at the proxy,
  trust the tenant CA and choose how clients are identified.
- [Users and tenants](admin-users-and-tenants.md): more users, more
  tenants and the licence key, on a licensable installation.
- [Certificates](certificates.md): the tenant CA and the certificates
  the proxy trusts and presents upstream.
