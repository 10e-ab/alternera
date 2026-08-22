# Observatory in Compiled Mode (Feature 027)

Observatory — the built-in system/load-test dashboard — runs from compiled
releases, targets multiple hosts, and schedules tests from the database.
This document covers deployment, configuration, and the migration from the
pre-027 setup.

## Runner bundle

A release image built normally (`docker build .`) includes a pre-built
**runner bundle** at `/app/runner`: the `system_test/`, `load_test/` and
`conformance/` suites, a `MIX_ENV=dev` build of the app with all
dependencies (the suites require dev/test-only packages), a pre-warmed
`Mix.install` cache for the load-test script, the Elixir/OTP toolchain, and
the conformance-suite binaries (`h2spec`, built from source in the
`h2spec-build` stage so arm64 images work too — see
[CONFORMANCE_TESTING.md](CONFORMANCE_TESTING.md)). Nothing compiles or
fetches at run time; the bundle is marked usable by
`/app/runner/RUNNER_MANIFEST` (also carries the git SHA/branch baked at
build).

- Slim image (no Observatory execution): `docker build --build-arg OBSERVATORY_RUNNER=0 .`
  The dashboard then shows a "runner not available" state; runs are refused
  cleanly.
- Contract + smoke test: `scripts/verify_observatory_runner.sh`
  (see `specs/027-observatory-compiled-mode/contracts/runner_bundle.md`).
- `OBSERVATORY_RUNNER_ROOT` overrides the bundle location (default
  `/app/runner` in releases; the source tree itself in a dev checkout).

The runner's system tests connect to the instance's own Postgres. The
runner evaluates dev config at spawn time, so the standard `DB_HOST`,
`DB_PORT`, `DB_USER`, `DB_PASSWORD`, `DB_NAME` container env vars apply to
it as well — point them at the same database the release uses.

## Targets

**Authorization (option B):** targets and schedules are instance-level
operator data — target records carry other environments' hosts and stored
credentials. The Config tab and non-local target selection require a
super-admin dashboard user; the MCP `list_observatory_targets` /
`list_observatory_schedules` tools and the run tools' non-local `target`
argument require a `super_admin` API key. Per-tenant `test_admin` /
`tenant_admin` keys keep the pre-027 capability: runs against the implicit
**local** target only. Manual runs record `triggered_by` attribution
(key role/tenant or dashboard user) in the run's config.

Test destinations are **Target** records (Observatory → Config tab):
proxy host/port, dashboard scheme/host/port, per-suite API keys (stored
Vault-encrypted; never displayed back), per-suite tenant IDs on the target
instance, and an optional `telemetry_node` for server-metrics RPC.

- A **local** target is seeded automatically at boot (tenants resolved by
  the "System Test"/"Load Test" names; API keys imported once from the
  legacy `.system_test_api_key`/`.load_test_api_key` files when present).
  It cannot be deleted; edits are preserved across restarts.
- Every run — manual, scheduled, or MCP — executes against exactly one
  target, recorded on the run together with a snapshot of the hosts used.
- **Remote target prerequisites** (set on the *remote* instance):
  `TEST_MODE_ENABLED=true` and an `SSRF_CONNECT_ALLOWLIST` covering the
  test mock hosts. The pre-run check distinguishes *unreachable*,
  *authentication failed*, and *test mode not enabled*.
- Targets without a `telemetry_node` simply omit server-side metrics —
  the run still completes.
- Load-test numbers include network distance between the Observatory host
  and the target; compare runs across targets with care (the run detail
  page shows the target).

## Portable test identities (basic-auth mode)

The suites' historical proxy identity is source-IP binding to loopback
aliases (127.0.0.3/5 system, 127.0.0.4 load) — meaningless from a remote
Observatory host, where all traffic shares one egress IP. Runs against
**non-local targets therefore default to basic-auth identity mode**
(`Target.test_auth_mode`: `auto` | `ip` | `basic` | `none`):

- At suite bootstrap, the runner mints per-run credentials on the target via
  `POST /api/test/tenants/:id/test-identities` (test-mode API, target API
  key): dedicated basic-auth proxy users, rotated on every mint, plaintext
  returned once and held only in the run's memory — never persisted by
  Observatory (no Target fields, no run history).
- Every proxy connection then authenticates with `Proxy-Authorization`
  (including on CONNECT for HTTPS flows). No loopback aliases are needed.
- Tests whose *subject* is IP-based auth are tagged `requires_ip_auth` and
  excluded automatically in basic mode, as are **h2c** tests — cleartext
  prior-knowledge HTTP/2 carries no pre-stream header, so h2c remains
  IP-attributable only (documented limitation; the `http2c` load protocol is
  skipped with a clear message).
- The local target keeps IP mode by default, so local dev behavior is
  unchanged.

Note: the `x-test-tenant-id` request header some suite docs mentioned was
never implemented server-side; basic-auth mode is the real portable
mechanism.

### No-identity mode (`none`)

Some targets sit behind a front-end that authenticates *for* the suite, so
the suite itself must send nothing. The case this was added for is the
**companion tunnel** (feature 029 phase 2): the tunnel exposes a local
plaintext proxy port, relays it to the secure ingress over mTLS, and its
pinned client certificate is the identity the proxy records. A suite that
also sent basic credentials or bound a source IP would either conflict with
that identity or fail outright.

Selecting `none` (`TEST_AUTH_MODE=none` on the wire) means:

- No source bind, no `Proxy-Authorization` header, and nothing minted or
  registered at bootstrap — `TestIdentity.provision!/0` and
  `LoadTest.Setup.provision!/0` are no-ops.
- The same exclusions as basic mode apply (`requires_ip_auth` and the
  loopback-alias tags) — those tests have source-IP auth as their subject.
- The target's **API key is still required**: it authenticates the suite to
  the target's test-mode API on the Phoenix port (tenant reset, bootstrap),
  which is independent of how proxy traffic authenticates.
- Point the target's proxy host/port at the tunnel's local listener (e.g.
  `127.0.0.1:20000`), and the Phoenix host/port at the instance itself.
- Unlike basic mode, **h2c is fine** — the identity does not ride on the
  inner protocol, so a protocol with no credential path on the wire is still
  attributable via the tunnel's certificate.

## Schedules

Schedules are DB records (Observatory → Config tab): cron expression
(validated on save), test type, run options (protocols/scenarios/payload/
warmup/multiplier or test files), and a target. A minutely worker fires due
schedules; changes take effect without restart. Runs stay serialized
(single Observatory queue slot) regardless of how many schedules fire.

## Run execution is pinned to one instance

Several instances sharing one database also share the Oban `observatory`
queue, so without pinning any of them could pick up any run's job. That
breaks two things: run rows and live output are delivered over **node-local**
PubSub and ETS, so a run executed on instance B never appears in the tab
watching on instance A (it completes correctly, and shows up on reload); and
in the self-update chain the git pull and compile happen on one instance's
filesystem, so a `TestWorker` landing elsewhere would test the wrong code.

Each instance therefore starts a private queue named
`observatory_instance_<instance id>` at boot and jobs are enqueued onto it:

| Enqueued by | Job | Pinned to |
|---|---|---|
| Observatory UI (manual trigger) | `PullWorker` | the instance serving the tab |
| `PullWorker` | `TestWorker` / `RestartWorker` | itself (filesystem + watcher) |
| `RestartWorker` | `TestWorker` | itself (survives the restart) |
| `ScheduleWorker` (scheduled runs) | `PullWorker` | **not pinned** — see below |

Scheduled runs stay on the shared `observatory` queue because no tab is
watching them, so resilience matters more than affinity: any live instance
can take the job instead of it being stranded on a downed one. Whichever
instance picks it up then pins the rest of that chain to itself.

**Operational notes:**

- The queue name comes from `INSTANCE_ID` (or the node name) via
  `InstanceIdentity`. It must be **stable across restarts** — the self-update
  flow enqueues the post-restart `TestWorker` before halting and relies on the
  rebooted instance polling the same queue name. A value that changes every
  boot (a random UUID) would strand it.
- A job pinned to an instance that never returns waits on a queue nobody
  polls. `StuckRunCleanupWorker` fails the run after the pending timeout and
  cancels its queued jobs, so the run cannot spring back to life if that
  instance later rejoins.
- In Oban Web, an instance's run jobs appear under its own queue name, not
  under `observatory`.

### Migration from pre-027 cron env vars

`OBSERVATORY_SYSTEM_CRON` and `OBSERVATORY_LOAD_CRON` **no longer do
anything** (they were compile-time config and never worked in releases
anyway). Recreate them as schedules in the UI, e.g.:

| Old env var | Replacement |
|---|---|
| `OBSERVATORY_SYSTEM_CRON="0 * * * *"` | Schedule: cron `0 * * * *`, type *system*, target *local* |
| `OBSERVATORY_LOAD_CRON="0 2 * * *"` | Schedule: cron `0 2 * * *`, type *load*, target *local* |

`OBSERVATORY_CLEANUP_CRON` is also retired; stuck-run cleanup is fixed at
every 5 minutes.

## Self-update (dev checkouts only)

The pull → `mix deps.get` → `mix compile` → restart chain runs only where
it can: a git checkout with `mix` on PATH. Compiled deployments skip it
automatically (logged), run the tests against the deployed code, and record
`self_update_ran: false` on the run — releases update by redeploying the
image. Dev-checkout behavior is unchanged.

## Telemetry / PROXY_NODE

The load-test harness no longer hardcodes `reactive_proxy@127.0.0.1`:

- Observatory-driven runs pass `PROXY_NODE` from the target's
  `telemetry_node` (omitted ⇒ RPC skipped).
- Standalone `./load_test/run_load_test.sh` keeps the historical local-node
  default; override with `PROXY_NODE`, disable with `PROXY_NODE=none`, and
  set `PROXY_COOKIE` if the target node's cookie differs.
