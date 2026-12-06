# Observatory in Compiled Mode

Operator runbook for the Observatory — the built-in system, load,
conformance and download test dashboard — on a release image: what the image
carries, what to configure, and what a remote target needs.

How runs are queued, serialized, pinned to an instance and aborted is
described in the internals guide,
[Testing and the Observatory](../internals/chapters/testing-and-observatory.adoc).
This document covers only what an operator sets up.

The Observatory is off by default; `OBSERVATORY_ENABLED=true` turns it on.

## Runner bundle

A release image built normally (`docker build .`) includes a pre-built
**runner bundle** at `/app/runner`:

- the `system_test/`, `load_test/`, `conformance/` and `download_test/`
  suites;
- a `MIX_ENV=dev` build of the app with all dependencies (the suites need
  dev-only packages);
- a pre-warmed `Mix.install` cache for the load-test script;
- the Elixir/OTP toolchain;
- the conformance binaries `h2spec` (built from source in the `h2spec-build`
  stage, so arm64 images work) and `testssl.sh` — see
  [CONFORMANCE_TESTING.md](../CONFORMANCE_TESTING.md).

Nothing compiles or fetches at run time. The bundle is marked usable by
`/app/runner/RUNNER_MANIFEST`, which also carries the git SHA and branch
baked at build time; the image has no git binary, so run history takes its
SHA and branch from there.

- **Slim image** (no Observatory execution):
  `docker build --build-arg OBSERVATORY_RUNNER=0 .` The image then has no
  bundle, and the Observatory page refuses to start runs.
- **Smoke test** of a built image: `scripts/verify_observatory_runner.sh`.
- **`OBSERVATORY_RUNNER_ROOT`** overrides the bundle location. The default
  is `/app/runner` in a release and the working directory, i.e. the source
  tree itself, in a dev checkout.

The runner is a second, `dev`-environment BEAM, and it reads the database
settings from the same `DB_HOST`, `DB_PORT`, `DB_USER`, `DB_PASSWORD` and
`DB_NAME` variables the release does. Leave them pointing at the release's
database; the suites connect to it directly.

## Run types

| Type | What it runs | Credentials / tenant | Targets |
|------|--------------|----------------------|---------|
| `system` | the `system_test/` suite | system key + system tenant | any |
| `load` | the `load_test/` scenarios | load key + load tenant | any |
| `conformance` | external protocol suites (h2spec, Autobahn, testssl.sh, HTTP Garden, Http11Probe) | system key + system tenant | **local only** |
| `download` | Maven large-file verification | load key + load tenant | any |

Only one run executes at a time, whatever its type; a run that has to wait
shows as queued in the run list and can be aborted there.

**Download runs need `docker` on the machine running the Observatory.** Maven
executes in a `maven:3-eclipse-temurin-21` sidecar (`MAVEN_IMAGE` overrides
it), because the proxy image ships no JDK. When the Observatory itself runs
in a container and talks to the host's docker daemon, set `HOST_PROJECT_DIR`
so bind-mount sources resolve on the host, as the docker-based conformance
suites require. A download run is refused while a load run is active, since
it rotates the load tenant's minted credentials. Operator guide:
[../download_test/DOWNLOAD_TEST.md](../../download_test/DOWNLOAD_TEST.md).

## Targets

A **Target** (Observatory → Config tab) is a test destination: proxy
host/port, dashboard scheme/host/port, a system and a load API key (stored
encrypted, never displayed back), the system and load tenant ids on the
target instance, an identity mode, and an optional `telemetry_node`.

- A **local** target is created at boot. Its tenants are resolved by the
  names "System Test" and "Load Test", and its API keys are imported once
  from `.system_test_api_key` / `.load_test_api_key` in the working
  directory when those files exist. It cannot be deleted, and an existing
  local target is never overwritten, so edits survive restarts.
- Every run — manual, scheduled or MCP — executes against exactly one
  target, recorded on the run with a snapshot of the hosts used.
- Load-test numbers include the network distance between the Observatory
  host and the target; compare runs across targets with care.

**Who may configure and use targets.** Targets and schedules are
installation-level data: a target holds another environment's hosts and
stored keys. The Config tab and the choice of a non-local target need a
super-admin dashboard user. Over MCP, `list_observatory_targets`,
`list_observatory_schedules` and a non-local `target` argument on the run
tools need a `super_admin` API key; a tenant's `test_admin` or
`tenant_admin` key can run against the local target only. A manual run
records who started it.

### What a target instance needs

Both settings are read on the **target**, at boot, and both apply to the
local target of a release as much as to a remote one. A dev checkout sets
the second by default and the first when started with
`TEST_MODE_ENABLED=true`.

**`TEST_MODE_ENABLED=true`.** Every `/api/test` route answers 403 without
it, and the suites reset and configure their tenants, mint identities and
fetch the tenant CA through those routes. It also lets the suites' key,
which is bound to one test tenant, configure the extra tenants a test
creates through `/api/system`. The Observatory checks this before every run
on every target: it calls `GET /api/test/metrics/report`, and a refusal
ends the run as an error reading "Target is not test-enabled". Never set
this on a real production instance.

**`SSRF_CONNECT_ALLOWLIST`.** The system and load suites start their mock
upstreams on the machine that runs the suite and ask the proxy to reach
them as `localhost`. A release blocks upstream dials to loopback, private
and link-local addresses unless the *host name as requested* is on this
comma-separated list, which is empty by default. An entry answers for a
reverse site's upstream alone unless it ends in `@forward` or `@both`, and
the suites reach their upstreams through both doors, so the target needs:

```
SSRF_CONNECT_ALLOWLIST=localhost@both,127.0.0.1@both
```

Nothing checks this before a system or load run. Without it the run
starts, and the proxied requests fail: `502` with a body ending in
`request blocked by SSRF protection`, or `403 Access denied` on a tunnel.
The conformance suites that need a name on the list say so in their own
preflight. A download run does not need it, since it dials Maven Central.

**A target on another machine.** There `localhost`, as the proxy resolves
it, is not the machine running the suites.

- The load suite takes the name to ask for from `LOAD_TEST_TARGET_HOST`,
  set in the *Observatory instance's* environment, which the runner
  inherits. Point it at a name the target can reach the Observatory host
  by, and put that name on the target's allowlist if it resolves to a
  private address.
- The system suite always asks for `localhost`. It therefore runs only
  against a target that shares the Observatory host's loopback: the same
  machine, or a container on the host network.
- Download runs have no such constraint.
- `docker-compose.prod.yml` binds the web port to `127.0.0.1`, so a target
  deployed with it answers on Caddy's `https` port 443, not on `:4000`.

The pre-run check tells *unreachable*, *authentication failed* and *test
mode not enabled* apart.

## Identity modes

The suites' historical proxy identity is a source address bound to a
loopback alias (`127.0.0.3` and `127.0.0.5` for system tests, `127.0.0.4`
for load tests). That means nothing from a remote Observatory host, where
all traffic leaves from one address, so each target has an identity mode
(`test_auth_mode`):

| Mode | Behaviour |
|------|-----------|
| `auto` (default) | `ip` for the local target, `basic` for every other |
| `ip` | bind to the loopback aliases; the target's IP-authenticated proxy users match them |
| `basic` | mint basic-auth credentials on the target and send `Proxy-Authorization` |
| `none` | send no proxy identity at all |

### Basic mode

At bootstrap the suite mints per-run credentials on the target through
`POST /api/test/tenants/:id/test-identities` (test-mode API, the target's
API key). They are held only in the run's memory: the Observatory stores
them neither on the target nor in run history. Every proxy connection then
authenticates with `Proxy-Authorization`, including on CONNECT, and no
loopback aliases are needed.

Tests whose subject is source-address authentication are excluded
automatically, and the system suite also skips its cleartext HTTP/2
prior-knowledge cases.

### No-identity mode (`none`)

Use this when something in front of the proxy authenticates *for* the
suite, so the suite itself must send nothing. The case it exists for is the
companion tunnel: it exposes a local plaintext proxy port, relays it to the
secure ingress over mTLS, and its client certificate is the identity the
proxy records. A suite that also sent basic credentials or bound a source
address would conflict with that identity.

- Nothing is bound, sent or minted at bootstrap.
- The same source-address tests are excluded as in basic mode.
- The target's **API key is still required**: it authenticates the suite to
  the target's test-mode API on the web port, which is independent of how
  proxy traffic authenticates.
- Point the target's proxy host/port at the tunnel's local listener (for
  example `127.0.0.1:20000`) and the dashboard host/port at the instance
  itself.

## Schedules

Schedules are database records (Observatory → Config tab): a cron
expression (validated on save), a test type, run options and a target. A
worker ticks every minute and fires the schedules that are due, so a change
takes effect without a restart. However many schedules fire, their runs
execute one at a time.

### The retired cron variables

`OBSERVATORY_SYSTEM_CRON`, `OBSERVATORY_LOAD_CRON` and
`OBSERVATORY_CLEANUP_CRON` are not read. Recreate the first two as
schedules:

| Old variable | Replacement |
|---|---|
| `OBSERVATORY_SYSTEM_CRON="0 * * * *"` | Schedule: cron `0 * * * *`, type *system*, target *local* |
| `OBSERVATORY_LOAD_CRON="0 2 * * *"` | Schedule: cron `0 2 * * *`, type *load*, target *local* |

Stuck-run cleanup runs every 5 minutes and is not configurable.

## Several instances on one database

A manual run executes on the instance whose Observatory page started it,
on a private queue named `observatory_instance_<instance id>`. A scheduled
run can be picked up by any live instance, which then keeps the rest of
that run to itself.

- The instance id comes from `INSTANCE_ID`, or the node name when it is
  unset, and must be **stable across restarts**. The self-update flow
  enqueues the post-restart test job before halting and relies on the
  rebooted instance polling the same queue name; a value that changes on
  every boot strands it.
- A run pinned to an instance that never returns is failed by the stuck-run
  cleanup after the pending timeout.
- In Oban Web, an instance's run jobs appear under its own queue name, not
  under `observatory`.

## Self-update (dev checkouts only)

The pull, `mix deps.get`, `mix compile`, restart chain runs only where it
can: a git checkout with `mix` on the PATH. A release skips it, tests the
deployed code, and records `self_update_ran: false` on the run. Releases
update by redeploying the image.

## Server telemetry (`PROXY_NODE`)

The suites can call into the target's node over distribution for
server-side figures.

- Observatory-driven runs pass `PROXY_NODE` from the target's
  `telemetry_node`. The local target without one falls back to the
  Observatory's own node; any other target without one omits the variable,
  and the run completes without server-side metrics.
- A standalone `./load_test/run_load_test.sh` defaults to
  `alternera@127.0.0.1`. Override it with `PROXY_NODE`, disable it with
  `PROXY_NODE=none`, and set `PROXY_COOKIE` when the target node's cookie
  differs.
