# Observatory in Compiled Mode (Feature 027)

Observatory — the built-in system/load-test dashboard — runs from compiled
releases, targets multiple hosts, and schedules tests from the database.
This document covers deployment, configuration, and the migration from the
pre-027 setup.

## Runner bundle

A release image built normally (`docker build .`) includes a pre-built
**runner bundle** at `/app/runner`: the `system_test/` and `load_test/`
suites, a `MIX_ENV=dev` build of the app with all dependencies (the suites
require dev/test-only packages), a pre-warmed `Mix.install` cache for the
load-test script, and the Elixir/OTP toolchain. Nothing compiles or fetches
at run time; the bundle is marked usable by `/app/runner/RUNNER_MANIFEST`
(also carries the git SHA/branch baked at build).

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
(`Target.test_auth_mode`: `auto` | `ip` | `basic`):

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

## Schedules

Schedules are DB records (Observatory → Config tab): cron expression
(validated on save), test type, run options (protocols/scenarios/payload/
warmup/multiplier or test files), and a target. A minutely worker fires due
schedules; changes take effect without restart. Runs stay serialized
(single Observatory queue slot) regardless of how many schedules fire.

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
