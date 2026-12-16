# Alternera

An HTTP proxy that records everything passing through it — then lets you act on
what it caught: search it, rewrite it with pipelines, answer it with mocks, turn it
into tests, replay it.

You get queryable history, not a scrolling log. Every exchange, body, timing and
TLS detail is a row you can still query weeks later.

Built for traffic you don't fully control: debugging a third-party API, capturing
a real request as a regression test, or standing in for an upstream that isn't
ready yet.

HTTP/1.1, HTTP/2 and WebSocket all ride one streaming path — bytes go upstream as
they arrive, so interception never buffers whole messages.

## What it does

**Records** every exchange — request and response headers and bodies, timing,
the inbound and outbound connections, TLS details, certificate errors and
WebSocket messages. Large bodies go to disk and are referenced from the row. The
recording policy is never to drop: buffers absorb bursts, flushers retry, and
back-pressure slows traffic instead of shedding it.

**Intercepts HTTPS** by terminating `CONNECT` tunnels with a per-host
certificate minted from its own CA, so encrypted traffic is recorded in the
clear. Tunnels can also be passed through blind per configuration.

**Rewrites and answers** traffic. A **pipeline** matches requests and runs
ordered steps on them: transform a request or response, or override the
tenant's retry policy, timeout or upstream protocol for those requests. A
**mock** short-circuits a request so the upstream is never touched; a **spy**
observes without changing anything.

**Turns traffic into tests.** A recorded exchange becomes a test with matching
conditions and assertions. Tests can be organised into scenarios, run on demand,
and checked for staleness when the upstream they were captured from drifts.

**Exposes everything programmatically** through a JSON:API and an MCP server, so
an AI agent or a script can search exchanges, fetch bodies, create tests and run
suites.

## It is also an API gateway

The reverse proxy publishes your own APIs, so the same node can stand in
front of them as a gateway, and everything above still applies to what
passes through it:

- **Clients sign in** at a site with an API key, a JWT or an introspected
  token from an identity provider the site trusts, a token from the
  tenant's own token endpoint, a client certificate, or a reserved client
  address. A site can require sign-in, make it optional, or leave it open.
- **Usage plans** give each client a rate, a burst and a daily or monthly
  quota, answer `429` to one over it, and count each client's usage.
- **Pipeline steps** control the traffic itself: a circuit breaker for an
  upstream that keeps failing, a response cache, a throttle that makes
  exchanges take turns, and checks of who the client is.
- **API definitions** keep an OpenAPI document of each API, with
  versioned releases and an active version. Requests and responses can be
  validated against it, **drift** shows where the definition and the
  pipelines disagree, and a definition can be generated from a pipeline.
- **Docs** for each definition are served as a browsable page with
  examples, saved by hand or taken from recorded traffic, and the
  definition itself as an OpenAPI document.

There is no developer portal where clients sign up for their own keys,
and no billing: keys and plans are given out by the tenant's
administrators.

## How it works

One node opens three kinds of front door, all sharing one database:

| Port | Surface | Accepts |
|---|---|---|
| `8888` | Forward proxy | Plain HTTP/1.1 proxy requests, HTTP/2 cleartext (prior knowledge or `Upgrade: h2c`), `CONNECT` tunnels, and TLS. TLS here is the *secure ingress*: terminated with the proxy's own certificate, optionally authenticating the client by certificate. |
| `8443` / `8080` | Reverse proxy | HTTPS and HTTP for hostnames registered as reverse sites. Off by default. |
| `4000` | Web application | LiveView UI, JSON:API under `/api`, MCP under `/mcp`, health probes. |

A request on the forward door passes through admission control, protocol
classification, authentication (password, source IP, or client certificate),
interception (pipelines, mocks, spies, tests), forwarding, and recording. Each of
those steps has a chapter in the [internals guide](docs/internals/).

## Quick start

You need **Docker** (for PostgreSQL 18) and, for the local path, **Elixir**. See
[Prerequisites](#prerequisites).

Both paths need an environment file first:

```bash
cp .env.example .env
```

`.env.example` ships no secrets. In development you can leave
`SECRET_KEY_BASE` and `TOKEN_SIGNING_SECRET` commented out, as they are:
`config/runtime.exs` generates a signing key per checkout into `.dev_secrets/`
(gitignored) when the variable is unset or holds a placeholder such as
`generate_with_mix_phx_gen_secret`, so no key is shared between clones. Set
them to real values — `mix phx.gen.secret` — if you want to control them
yourself, and note that in production both are **required**: the app refuses
to boot without them, and with a placeholder for `TOKEN_SIGNING_SECRET`.

> The dev endpoint binds all interfaces with origin checking off. It is a
> development server; put it behind something before exposing port 4000.

### Option 1 — Elixir locally, PostgreSQL in Docker

The usual development setup: fastest to iterate on, and the app runs on your
host so it sees real client addresses.

```bash
docker compose up -d postgres
```

```bash
mix setup
```

```bash
mix phx.server
```

### Option 2 — Everything in Docker

```bash
docker compose up -d --build
```

This builds the app from `Dockerfile.dev` and runs it with host networking, so
the ports below are reachable directly on your machine. The entrypoint migrates
and seeds on every start.

## First run

1. **Open the web interface** at <http://localhost:4000>.

   On the first visit the app asks you to set the administrator password —
   the seeds deliberately create no usable password. Complete this before
   exposing the instance to a network. Afterwards, sign in with `admin`.

   Lost it? Run `mix alternera.reset_admin_password` on the server.

2. **Point an HTTP client at the proxy**, `http://localhost:8888`. For HTTPS
   interception, install the proxy's CA certificate — it mints per-host
   certificates from it. Without that, clients will reject the intercepted
   connection.

3. **Watch it arrive.** Live traffic is at `/monitor`, recorded history at
   `/search`, and configuration at `/settings`.

## Prerequisites

- **PostgreSQL 18+** — required, not a preference: the traffic tables are
  partitioned on native `uuidv7()` and use `uuid_extract_timestamp()`.
- **Elixir 1.19+** with Erlang/OTP. Development, CI and the Docker images are
  pinned to Elixir 1.20.4 / OTP 29 (`.tool-versions`); only 1.20 is tested.
- **Docker** and Docker Compose — for PostgreSQL, and for the conformance
  suites.

**macOS:**

```bash
brew install elixir postgresql@18
```

**Ubuntu/Debian:** install Elixir and Erlang/OTP from
[Erlang Solutions](https://www.erlang-solutions.com/downloads/), and PostgreSQL 18
from [PGDG](https://www.postgresql.org/download/linux/ubuntu/).

Using the Dockerised PostgreSQL from the quick start avoids the database install
entirely.

## Configuration

Settings come from `.env` (see `.env.example` for the full annotated list) and
`config/`. The most common:

| | Default | |
|---|---|---|
| Web interface | `4000` | `PORT` |
| HTTP proxy | `8888` | `ALTERNERA_PROXY_PORT` |
| Reverse proxy | `8443` / `8080`, disabled | `ALTERNERA_REVERSE_PROXY_ENABLED`, `ALTERNERA_REVERSE_PROXY_TLS_PORT`, `ALTERNERA_REVERSE_PROXY_HTTP_PORT` |
| Database | `postgres:postgres@localhost:5432/alternera_dev` | `DB_*` or `DATABASE_URL` |

Timeouts are tunable through `ALTERNERA_INBOUND_*` and
`ALTERNERA_OUTBOUND_*`. Defaults allow 10 minutes for an upstream response
while keeping client-side timeouts short: inbound 30s for the initial request,
10s for headers, 60s for a body, 10 minutes idle; outbound 60s read, 30s
HTTP/1.1 pool checkout, 30s HTTP/2 call.

Several subsystems are dark until switched on: `PROBES_ENABLED`,
`SCENARIOS_ENABLED` and `OBSERVATORY_ENABLED` all default to false.

## Testing

```bash
mix test
```

**System tests** run end-to-end against a live proxy, so start the server first
(`mix phx.server`), then:

```bash
./system_test/run_system_test.sh system_test/proxy_flow_test.exs
```

Omit the filename to run the whole suite. Some tests need loopback aliases;
`--setup-network` creates them.

**Load tests** measure throughput by protocol and scenario:

```bash
./load_test/run_load_test.sh http -s 3
```

Protocols are `http`, `https`, `http2` and `websocket`; scenarios run 1 (light)
to 5 (overload). See [load_test/LOAD_TEST.md](load_test/LOAD_TEST.md) and
[load_test/TUNING.md](load_test/TUNING.md).

**Conformance suites** check protocol correctness against external tools —
h2spec, Autobahn, testssl.sh, HTTP Garden and a normative HTTP/1.1 probe:

```bash
./conformance/run_conformance.sh h2spec-reverse
```

Most require Docker. See
[docs/CONFORMANCE_TESTING.md](docs/CONFORMANCE_TESTING.md).

Before committing, `mix precommit` runs compilation with warnings as errors,
formatting, Credo and the tests that reference the uncommitted changes
(`mix test.changed`); CI runs the whole suite.

## Documentation

The [internals guide](docs/internals/) is the developer-facing description of
how the system works, one chapter per subsystem. The [user guide](docs/user/)
describes the application screen by screen; the running application serves it
at `/docs`.

Four operator documents in [docs/](docs/) cover deployment topics neither
guide does:

- [PRODUCTION_INSTALL.md](docs/PRODUCTION_INSTALL.md) — installing and deploying with `docker-compose.prod.yml`: `.env.prod`, migrations, the first seed
- [SECURE_INGRESS.md](docs/SECURE_INGRESS.md) — deploying TLS on the proxy port: certificate sources, rotation, capacity
- [STORAGE_CONFIGURATION.md](docs/STORAGE_CONFIGURATION.md) — where certificates, bodies and exports are stored on disk
- [OBSERVATORY_COMPILED_MODE.md](docs/design/OBSERVATORY_COMPILED_MODE.md) — running the Observatory from a release

## License

Alternera is **source-available** under the
[Elastic License 2.0](LICENSE). It is not an OSI-approved open-source license.
In plain terms, you may use, copy, modify and redistribute the software, run it
in production, embed it in your own products and run it internally at any scale,
free of charge, with three limitations:

1. You may not provide it to third parties as a hosted or managed service. The
   limitation is on hosting it for others, whether or not you charge.
2. You may not move, change, disable or circumvent the license key
   functionality, or remove or obscure any functionality it protects. The
   licensed features are visible in this repository on purpose; enabling them
   without a license is a breach of the license, not a configuration option.
3. You may not remove or alter the licensor's copyright and license notices.

The full text is short and is the only authoritative statement of the terms.
Commercial licenses that lift these limitations, and the license keys that
unlock the gated features, are available from 10e. The Alternera name is a
trademark of 10:e AB and is not covered by the license.

**Feature gates.** Some features in the code sit behind a license gate and
cannot be used without a license key. There is no licensed tier on offer yet.
The gates hold features that are still in development until they are ready for
release, and gated features may move to the free tier, as many already have.
Everything this README describes is free to use.
[docs/LICENSED_FEATURES.md](docs/LICENSED_FEATURES.md) lists the gated
features.

### Packages under Apache 2.0

The packages for building on Alternera are under the
[Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0) instead.
Each carries its own `LICENSE` and `NOTICE`:

- the plugin and resource SDKs, in a repository of their own,
  [alternera-sdk](https://github.com/10e-ab/alternera-sdk), which Alternera
  depends on: `alternera_plugin_sdk`, `alternera_plugin_editor`,
  `alternera_ui_kit`, `alternera_resource_sdk`, `alternera_resource_ui`;
- the Camel and Command steps and the plugin hosts' runtime they share, in
  [alternera-camel](https://github.com/10e-ab/alternera-camel):
  `alternera_plugin_hosts`, `alternera_plugin_camel` (with its Java host),
  `alternera_plugin_command`;
- the WebAssembly packages, in
  [alternera-wasm](https://github.com/10e-ab/alternera-wasm):
  `alternera_plugin_wasm_framework` (with the Rust host program
  `alternera_wasm_host`), `alternera_plugin_javascript`,
  `alternera_plugin_lua54`, `alternera_plugin_wasm_module`;
- the finance resource package, in
  [alternera-finance](https://github.com/10e-ab/alternera-finance):
  `alternera_resources_finance`;
- the Amazon SQS step, in
  [alternera-sqs](https://github.com/10e-ab/alternera-sqs):
  `alternera_plugin_sqs`;
- and the Anypoint MQ step, in
  [alternera-anypoint-mq](https://github.com/10e-ab/alternera-anypoint-mq):
  `alternera_plugin_anypoint_mq`.

Everything else under `packages/`, the core plugins included, is part of
Alternera and under the Elastic License 2.0. The third-party software the
WebAssembly packages bundle (QuickJS, Lua, wasi-libc, the Rust crates of the
host program) is listed with its licences in their
`priv/THIRD_PARTY_NOTICES.txt`.

## About

Alternera is developed by [10e](https://www.10e.se).

Copyright 2026 10:e AB. Licensed under the Elastic License 2.0, except the
packages listed above under Apache 2.0.
