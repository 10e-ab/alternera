# Multi-Instance Deployment Plan

> **Status of this document:** a dated decision record (written 2026-07 to
> 2026-08). The current description of the multi-instance mechanism is the
> internals guide (`docs/internals/`, "Multi-instance deployment" chapter).
> The `file:line` anchors below are as of writing and have not been kept
> current.

Status: **Phase 1 + CA-removal complete and MERGED TO MAIN** via PR #66
(merge `d4c6e97b`, verified on main 2026-07-18 — H6 compile retry, system-CA
removal, and the `drop_legacy_ca_certificates` migration are all present).
Remaining: H7/H8, Q1–Q4 quota policy, clustering, and the production LB
rollout — see **"Production LB rollout — round-one scope"** below (decided
2026-07-18).

## Implementation progress (committed)

Commits on `feature/multi-instance-deployment`, oldest first:

| Commit | Summary |
|--------|---------|
| `618f9f04` | **Phase 1 multi-instance core** — see details below. |
| `8e48988e` | **Auto-provision per-tenant CA on tenant create** (`TenantCaProvisioner`, `Accounts.Changes.GenerateTenantCa`; async, sandbox-skipped). |
| `2cd70b6e` | **Cert-resolution bug fix** — `SettingsCache` called `get_active_for_tenant` without `tenant:` → `TenantRequired` swallowed → **every** tenant fell back to the system CA. Pass `tenant:` + `not_found_error?: false` + log real errors. |
| `feccdfdb` | **`TenantCaBackfill`** — generate an **inactive** default CA for existing tenants with none (RPC-invokable; `:activate` opt for the deliberate cutover). |
| `7d4dd9b5` | **Instance-safe observatory run cleanup** — `observatory_test_runs.instance_id` (re-stamped on `:start`); boot fails this instance's `:running` orphans; `OrphanSweepWorker` fails dead instances' `:running` runs. |
| `3c86d498` | **Random serials, remove serial-file mechanism (H5b)** — random 128-bit `-set_serial`; deleted `.srl` files/locking/recovery/even-length repair + the sign-retry (fixes the retry→system-CA fallback bug and the cross-node duplicate issuer+serial bug). |

### Phase 1 multi-instance core (`618f9f04`) — the correctness core
2 instances against the shared DB no longer corrupt each other's rows.
- ✅ `AlterneraProxy.InstanceIdentity` (`INSTANCE_ID` env → `node()` fallback, persistent_term, init at boot).
- ✅ `instance_registry` heartbeat table (`Monitoring.InstanceRegistry` + `Monitoring.InstanceHeartbeat`, ~15s upsert, dead after ~90s; supervised in the **application** tree, not the recording island).
- ✅ `instance_id` on `inbound_connections`/`outbound_connections`/`websocket_sessions`; sweeps rescoped to `instance_id = me` (boot conn sweep, boot WS H1, periodic WS H3).
- ✅ `Workers.OrphanSweepWorker` (Oban, 1min): closes DEAD instances' rows (self excluded) + legacy `NULL` rows past 1h grace; reaps stale registry rows.
- ✅ `PassthroughStatsAggregator` (D1) → Oban cron `Workers.PassthroughStatsWorker` (once cluster-wide).
- Tests: `orphan_sweep_worker_test`, `instance_registry_test`, `test_run_orphan_cleanup_test`, `tenant_ca_provisioner_test`, `tenant_ca_backfill_test`, `settings_cache_active_certificate_test`, updated `certificate_manager_test`.

## What's left

### CA-removal initiative (finish it)
Goal: no installation-wide default CA; every active tenant uses its own CA.
Done above: auto-provision on create, backfill, cert-resolution fix, random
serials.
1. ✅ **DONE — Enforce the invariant + drop the system-CA fallbacks.** A real
   tenant (non-nil) with no active CA now → **passthrough** (blind tunnel),
   never the shared system CA. Enforcement lives in
   `CertificateManager.get_or_generate_certificate/3` (up-front `no_active_ca?/1`
   guard, checked *before* the leaf cache so a stale system-CA leaf can't sneak
   past) and returns `{:error, :no_active_ca}`. `get_ca_paths_for_tenant/2` was
   rewritten to a tagged `{:ok, {cert, key}} | {:error, :no_active_ca}` return,
   materializes the tenant CA from the DB on demand (multi-instance: files may
   live only on the activating node), and refuses the system-CA fallback for
   tenants. In `connect.ex`, the CONNECT intercept already falls back to
   passthrough on `{:error, _}`; it now tags the fallback stat
   `reason: :no_active_ca` and logs it at info (expected behavior, not an error).
   The mock/test island is tenant-aware: it uses the leaf paths returned by
   `get_certificate_for_domain/2` (tenant's `cert-<id>/domains/` dir) instead of
   recomputing the system `ssl_certs_dir`. **nil-tenant carve-out kept:** the
   tenant-less path (mix tasks, bundle tooling) still signs off the system CA —
   the MITM intercept never takes it (`should_intercept_connect?(nil, _)` is
   false). Tests: new invariant cases in `certificate_manager_test`; bundle
   builder tests provision a real tenant CA for the happy path and assert
   `:no_active_ca` without one. *Behavior-changing for any tenant still on the
   system CA — safe now that backfill + auto-provision give every tenant a CA;
   still requires clients to trust their tenant CA before intercept resumes.*
2. ✅ **DONE — Removed system-CA generation + endpoints (the H5 kill).**
   `CertificateManager.init/1` no longer generates or loads an
   installation-wide CA (dropped `generate_ca_certificate/0`,
   `load_ca_certificate/0`, `get_ca_certificate/0`, the write-only `State`
   struct, the `ca_key_file/0` helper, and system-CA validation). There is now
   **no system CA anywhere**: the tenant-less (nil) signing path is refused with
   `{:error, :no_active_ca}` alongside the no-active-CA tenant path. Retired the
   `/download-certificate` and `/api/certificates/app-ca/bundle` routes +
   controller actions, and the bundle-builder app-CA functions
   (`get_app_ca_info/0`, `list_app_domain_certificates/0`,
   `build_bundle_for_app_ca/0`). The `test_ssl` mix task (built on nil-tenant
   system-CA signing) was deleted. **Settings UI rewrite:** the "Application CA"
   card is gone; the SSL Certificates tab now detects the **current tenant's
   active CA** and personalizes the whole install guide to it — the download
   button targets `/api/certificates/tenant/:cert_id/download`, the per-OS +
   tool-config commands (and their copy-to-clipboard text) interpolate the
   tenant CA's actual download filename (`@ca_filename`), and a warning state is
   shown when the tenant has no active CA (HTTPS interception disabled →
   passthrough). Tests across `certificate_manager_test` (rewritten to provision
   a tenant CA and exercise tenant-scoped signing), `certificate_controller_test`,
   `certificate_bundle_builder_test`, `settings_live_test`, `csp_headers_test`,
   and `route_protection_test` updated; the `ssl_certificates_advanced` system
   test dropped its obsolete CA-retrieval + serial-file cases.
   - Migration reality: switching a tenant to its own CA is a **client-side
     re-trust** event per tenant — inherent, can't be coded around. With the
     system CA fully removed, any tenant without an active CA now falls to blind
     passthrough (no interception) until its clients trust the tenant CA.

### Multi-instance hazards still open (Phase 2–4)
- **H5c** — ✅ **NOT AN ISSUE (verified 2026-07-13, stale hazard).** The live
  upstream-trust path is `SSL.UpstreamCaCertificate` (table
  `upstream_ca_certificates`), which stores the PEM **in the DB** (`cert_pem`);
  `certificate_verifier.ex load_custom_ca_certs/1` reads `cert_pem` straight
  from the row, decodes it in-memory, and feeds the SSL `cacerts` option — **no
  disk, node-agnostic**. All uploads (UI `ssl_verification_tab`/`ssl_errors_tab`,
  MCP `create_upstream_ca_cert`) go through this resource. The disk-writing
  `Accounts.CaCertificate` (table `ca_certificates`, `certificate_file_path`)
  that the original hazard named is **orphaned legacy**: nothing reads its file
  for TLS (zero `certificate_file_path` consumers) and no production path creates
  it (only `certificate_extractor_test` + the expiry-checker's `valid_until`
  scan touch it). So the prescribed fix (add a `certificate_pem` column +
  materialize) would re-solve an already-solved problem on a dead resource.
  **Cleanup done (2026-07-13, merged via PR #66):** retired `Accounts.CaCertificate` —
  deleted the resource, its domain registration, the `Tenant` `has_many`, the
  expiry-checker scan (+ `:ca_cert` notification handling), and the stale
  `UpstreamCaCertificate` doc mention; refactored `certificate_extractor_test`
  off it; generated `drop_legacy_ca_certificates` migration (drops the
  `ca_certificates` table). ✅ Applied on dev (verified against
  `schema_migrations` 2026-07-18; the table is gone).
- **H6** — ✅ **DONE (2026-07-13, merged via PR #66).** Went with catch-the-conflict-
  and-retry (not the advisory lock: the compile runs in a separate `Task`/
  connection, so a `pg_advisory_xact_lock` can't span get_next_version→store
  without a long transaction). `CompilationSupervisor.compile_and_store_with_retry/4`
  wraps get_next_version→compile→store; on a *store* failure whose version now
  exists (`version_taken?/2`, a concurrent cross-node compile won the unique
  `(tenant_id, version)` insert) it recomputes the version and recompiles (the
  version is baked into the module name + bytecode, so a bare re-store won't do),
  bounded to 3 attempts. The GenServer already serializes same-node compiles, so
  this only fires cross-node. Regression + happy-path tests in
  `compilation_version_conflict_test.exs`.
- **H7** — `RateLimitManager` persistence clobber; key persisted counters by
  `instance_id`.
- **H8** — MCP `SessionStore` node-local ETS; LB stickiness for `/mcp` or move
  sessions to the DB.
- **Q1–Q4** — per-node quotas become N× (connection admission, rate limits,
  stream budget, auth ban). Policy decision (Phase 3).
- **Clustering** — make `DNS_CLUSTER_QUERY` first-class (fixes D5 cross-node
  live tail + D2/D3 cache-invalidation broadcasts); `RELEASE_DISTRIBUTION=name`.
- **`/up` health endpoint** + **preemptive drain** + **HAProxy** L4 config w/
  PROXY v1 + rolling-restart script — scoped in detail below (Phase 4).

## Production LB rollout — round-one scope (decided 2026-07-18)

Agreed scope for putting a load balancer in front of N proxy instances.
Not yet implemented; this section is the decision record.

1. **Unauthenticated `GET /up` readiness endpoint.** ✅ **BUILT** (2026-08-22,
   `AlterneraProxyWeb.UpController`): 200 when the listener is up with running
   accept workers, 503 while `:shutting_down` is set or there are no workers;
   body carries `draining` and `proxy.{port,acceptWorkers,activeConnections}`.
   No DB, no token, `cache-control: no-store`. Deliberately carries NO node
   identity — the endpoint is unauthenticated and `node()` would disclose the
   internal host/IP. `config/prod.exs` excludes the path from `force_ssl` (a
   301 would be read as healthy by any 3xx-tolerant LB check), and both
   `deploy/ha-example` HAProxy configs check it with
   `http-check expect status 200`.
   ✅ **The SIGTERM 503 window now exists** — closed by item 2 (2026-08-23).
   `:shutting_down` is still set too late to be seen (`terminate/2` runs after
   OTP has already stopped `AlterneraProxyWeb.Endpoint`, which is listed after
   `Proxy.Supervisor` and therefore terminated first), so the drain flag is
   set in `AlterneraProxy.Application.prep_stop/1` instead, which runs while
   the whole tree is still up. `/up` reports `reason: "shutting down"` for the
   terminate flag and `reason: "draining"` for a preemptive one.
   Original scope, unchanged:
   Reflects the
   `:shutting_down` persistent_term flag (503 when set) + proxy listener
   bound; expose `ConnectionTracker.count()` (and `counts_by_type/0`) in the
   body for drain observability. **Revision to item 10 below:** DB
   reachability must **NOT** fail the LB-facing check — SettingsCache is
   built to survive a DB outage and the node keeps proxying, so failing
   readiness on DB-down would pull *all* N nodes out of the LB for a shared
   dependency. Report DB state as an informational field (or a separate
   `/up/full`), not as the health verdict. The proxy port itself gets
   TCP-connect checks only.
2. **Preemptive drain hook.** ✅ **BUILT** (2026-08-23).
   `HttpProxyServer.start_draining/0` / `stop_draining/0` / `draining?/0`
   (delegating to `AlterneraProxy.Proxy.ProxyHelpers`) flip a
   `{HttpProxyServer, :draining}` persistent_term that takes `/up` to 503
   while the node **keeps accepting and serving exactly as before** — only
   the health-check answer changes, so nothing in flight is disturbed and
   there is no refused-connection window. Reachable over RPC on a running
   node:

   ```
   :rpc.call(:"alternera_proxy@host", AlterneraProxy.Proxy.HttpProxyServer, :start_draining, [])
   ```

   Deliberately a **separate flag from `:shutting_down`**: that one is read by
   the HTTP/1.1, HTTPS and CONNECT keep-alive loops to bail before their next
   request, which is right for a closing listener and wrong for a drain.
   `/up` reads both and reports `reason: "draining"` vs `"shutting down"`.
   `ProxyHelpers.reset_draining_on_boot/0` clears it at `Application.start/2`
   — `:persistent_term` outlives the application, so an in-VM restart would
   otherwise come back permanently out of rotation. `prep_stop/1` clamps the
   hold at 120s: a hold longer than the orchestrator's grace period gets
   SIGKILLed before the connection drain runs, which is worse than no hold.

   `Application.prep_stop/1` sets the same flag on SIGTERM before the
   supervision tree comes down, then holds for
   `ALTERNERA_PROXY_SHUTDOWN_DRAIN_HOLD_SECONDS`
   (`Defaults.shutdown_drain_hold_seconds/0`, default **0** so local restarts
   and test runs pay nothing) so the LB can actually poll and act. Size it to
   a few check intervals — HAProxy's default `inter 2s` with `fall 3` needs
   ~6s — and keep the orchestrator's stop grace period above
   hold + `ALTERNERA_PROXY_SHUTDOWN_DRAIN_SECONDS` + 5s. `prep_stop/1` never
   raises; a crash there would abort the orderly stop.

   `/health` reports a drained node as `UP` with `draining: true` rather than
   DOWN — the listener is healthy, an operator took it out of rotation on
   purpose, and paging someone mid-deploy for that would be wrong.

   Operator flow: drain → watch `ConnectionTracker.count()` fall → SIGTERM
   (the shutdown drain handles stragglers). HAProxy's
   `set server state drain` remains the LB-side second lever.

   Not built: an authenticated HTTP endpoint for the same lever. RPC is this
   project's documented ops path (see CLAUDE.md) and needs no new auth
   surface on an action that takes a node out of production.
3. **HAProxy topology:** `mode tcp`, `balance leastconn` (long-lived tunnels
   skew round-robin), `send-proxy` + `PROXY_PROTOCOL_ENABLED=true`, health
   checks against `/up` (`check port 4000`), 2–3 nodes, rolling deploys
   gated on `/up` green, orchestrator kill-grace >
   `ALTERNERA_PROXY_SHUTDOWN_DRAIN_HOLD_SECONDS +
   ALTERNERA_PROXY_SHUTDOWN_DRAIN_SECONDS + 5s`, alerting on fleet health.
   HAProxy itself made redundant (keepalived/VRRP or cloud VIP). Default
   drain budget of 10s is likely too short for production tunnels/WS —
   revisit (30–60s+).
   **⚠️ PROXY-header trust boundary (hard requirement, not hygiene):** with
   `PROXY_PROTOCOL_ENABLED=true` the app believes whatever client IP the
   header claims — that's what keeps IP auth working for arbitrary user IPs
   through the LB. The flip-side: anyone who can reach an instance's proxy
   port *directly* can forge `PROXY TCP4 127.0.0.1 ...` and impersonate any
   IP-authorized proxy user. Instances' proxy ports MUST be firewalled to
   accept connections only from the LB hosts. (Also the reason a NAT hop in
   front of the LB degrades IP auth to per-NAT granularity — the LB can only
   forward the source IP it actually sees, e.g. Docker Desktop's
   192.168.65.1 in the local example.)
4. **Quota semantics:** Phase 3 Option A — document connection quotas and
   rate limits as **per-instance** (effective ≈ N× configured), optionally
   divide at the settings layer. Global counters only if a real need shows.

### Deployment shape — Docker Compose per host (decided 2026-07-18)

Compose is the **per-host runtime**, not the orchestrator: it is single-host
by design, and the availability comes from 2–3 separate VMs. Shape:

- **A new production compose file per proxy VM** (do NOT reuse the dev
  `docker-compose.yml` — that one builds `Dockerfile.dev`, mounts source,
  runs `MIX_ENV: dev`, and co-hosts Postgres). Keep its hard-won details:
  `stop_grace_period` sized to the drain budget, `ulimits.nofile`,
  `network_mode: host` (skips Docker NAT/userland-proxy — matters at high
  connection counts — and avoids conntrack sizing surprises).
- Per-VM container: production `Dockerfile` release, pinned image tag
  (rollback = re-up previous tag), `restart: unless-stopped`, unique
  `INSTANCE_ID`, `PROXY_PROTOCOL_ENABLED=true`, production-sized
  `ALTERNERA_PROXY_SHUTDOWN_DRAIN_SECONDS` (30–60s) and
  `ALTERNERA_PROXY_SHUTDOWN_DRAIN_HOLD_SECONDS` (a few LB check intervals) with
  `stop_grace_period` > hold + drain + 5s.
- **HAProxy**: keepalived/VRRP pair — either tiny dedicated VMs (cleanest)
  or containers on the proxy VMs floating a VIP (fewer machines, coupled
  failure domains). Containerizing HAProxy in the same compose file is fine.
- **Postgres is the deliberate exception — never a compose service on a
  proxy VM.** Never-drop recording means a DB stall backpressures every
  instance (§5), so the DB deserves more HA care than the app: managed
  Postgres, or a dedicated host (+ streaming replica later).
- **Deploys**: a script looping over hosts — preemptive drain (item 2) →
  watch `ConnectionTracker.count()` fall → `docker compose pull && up -d` →
  `/up` green → next host. At 2–3 nodes this script IS the orchestrator.
- Declined: Kubernetes (operational weight unneeded at this scale), Swarm
  (legacy), Fly.io (a managed platform whose proxy would have to provide the
  LB, PROXY protocol and SIGTERM-managed restarts — the escape hatch if
  self-hosting stops being worth it).
- Note for later clustering: cross-host BEAM distribution needs EPMD +
  distribution ports open between VMs and `RELEASE_DISTRIBUTION=name`;
  workable with host networking.

### Web UI tier (Phoenix/LiveView + WebSockets) behind HAProxy (2026-07-18)

The web app (:4000) goes behind the same HAProxy, but in **`mode http`**
(unlike the proxy port's `mode tcp`) — HAProxy handles the WebSocket
upgrade natively and the connection becomes a tunnel. Findings from
LiveView-at-scale research:

- **Timeouts:** after upgrade, `timeout tunnel` supersedes client/server
  timeouts — set it generous (e.g. `timeout tunnel 1h`); keep normal
  `timeout client/server` moderate for plain HTTP. LiveView heartbeats
  every 30s, so anything ≥60s avoids idle kills.
- **Shared signing secrets are the actual cross-node requirement:** all
  instances must share `SECRET_KEY_BASE` (and LiveView signing salt) so the
  session cookie and the LiveView connect token verify on whichever node
  the WS lands on. With that in place, pure-WebSocket LiveView needs **no
  stickiness** — the WS may land on a different node than the dead render;
  state rebuilds on mount.
- **BUT: longpoll fallback breaks that.** The generated `app.js` enables
  `longPollFallbackMs` (Phoenix ≥1.7.11), and long-polling is a series of
  separate HTTP requests that must all find the same stateful process —
  requiring clustering, or stickiness, or disabling the fallback.
  **Decision: enable cookie stickiness on the UI backend**
  (`cookie SERVERID insert indirect nocache`) — harmless for WS, fixes
  longpoll, and **solves H8 for free** (node-local MCP sessions keep
  hitting the node that created them).
- **Clustering is effectively REQUIRED once the UI is balanced across
  nodes** (upgraded from "optional"): the monitor's live tail reaches other
  nodes only through `StreamBuffer.ClusterRelay` over distribution (D5), so a monitor session on node B is
  blind to traffic proxied through node A until nodes are clustered
  (`DNS_CLUSTER_QUERY` + `RELEASE_DISTRIBUTION=name`). Interim alternative
  if clustering is deferred: run the UI backend active/backup in HAProxy
  (all UI traffic to one node — its view of live traffic is still partial
  with N proxy nodes, so clustering remains the real fix; DB-backed
  history/search/replay work regardless).
- Health check `/up` per node; `check_origin`/`PHX_HOST` must be the
  public LB hostname; rolling restarts are already handled (Endpoint
  drainer + LiveView auto-reconnect/remount — users see a brief reconnect).

### Lifeboat fallback — investigated, deliberately SKIPPED (2026-07-18)

Considered: a minimal no-auth/no-DB/no-recording passthrough proxy as an
HAProxy `backup` server receiving traffic only when every fleet node is
down. **Decision: do not build it in round one.** Rationale:

- The failure modes it covers are thin: bad deploys are stopped at node 1
  by `/up`-gated rolling deploys; shared-DB outage is already survived by
  design (SettingsCache); infra death likely kills the lifeboat too unless
  it gets its own failure domain (real ops cost).
- It introduces an always-listening unauthenticated proxy (firewall/patch
  surface) and a **silent policy-bypass mode**: masking and host-bound
  credential injection quietly stop while traffic "works" — for tenants
  using the proxy as an enforcement point that is failure disguised as
  success. Traffic depending on injected credentials fails upstream anyway.
- The zero-cost fallback already exists client-side: unsetting
  `HTTPS_PROXY` is an explicit, client-owned bypass decision.

If a future deployment justifies it (clients that cannot be reconfigured,
contractual path-uptime, tenants preferring unrecorded traffic over none),
the shelved design ranked by cost: (a) **tinyproxy ≥1.11.3** behind
`Allow`-ACLs + `ConnectPort 443/80`, no `send-proxy` on its server line —
cheapest, but C with a 9.8-CVSS UAF-RCE history (CVE-2023-49606);
(b) **~50-line Go wrapper over `elazarl/goproxy`** — memory-safe,
maintained, minimal; MITM capability exists but stays unwired; best if the
team will own Go; (c) **bespoke ~300-line Elixir relay on ThousandIsland**
— CONNECT-first, deliberately crude plain-HTTP (`Connection: close`),
no-features-by-constitution; best team ownership. No maintained BEAM
forward proxy exists. Performance is not the deciding axis: Go tunnels get
`splice(2)` zero-copy (lower CPU/byte), but pure passthrough is so much
cheaper than MITM+recording that one node carries the fleet's load in
either language. Fail-open vs fail-closed should be a per-deployment
product decision, never a silent default. Any lifeboat needs anti-rot
canary traffic and a loud "lifeboat is taking sessions" alert (HAProxy
per-server stats).

Original goal / investigation follows.

Goal: run N instances of alternera_proxy in parallel for redundancy and
zero-downtime restarts/upgrades, behind a TCP load balancer, and understand the
performance implications.

---

## 1. Recommended target architecture

```
                      ┌──────────────────────────┐
   clients ──────────▶│  L4 TCP LB (HAProxy)     │
                      │  :8888 proxy (PROXY v1)  │
                      │  :443/:80 → Phoenix UI   │
                      └───────────┬──────────────┘
                          ┌───────┴────────┐
                          ▼                ▼
                   ┌────────────┐   ┌────────────┐
                   │ instance A │◀─▶│ instance B │   BEAM-clustered
                   │ 8888/4000  │   │ 8888/4000  │   (Erlang distribution,
                   └──────┬─────┘   └─────┬──────┘    Phoenix.PubSub :pg)
                          └───────┬───────┘
                                  ▼
                          ┌──────────────┐
                          │  Postgres    │  ONE shared DB
                          │  (+ Oban)    │
                          └──────────────┘
```

- **One shared Postgres database.** See §5.
- **Instances are BEAM-clustered** (Erlang distribution). Phoenix.PubSub is
  started with no adapter option (`{Phoenix.PubSub, name: AlterneraProxy.PubSub}`
  in `application.ex`), so it runs on the default `:pg` adapter, which fans out
  cluster-wide once nodes are connected. `DNSCluster` is already a dependency;
  it just needs `DNS_CLUSTER_QUERY` set (currently Fly-specific via
  `rel/env.sh.eex`). For non-DNS environments, add a libcluster static/gossip
  strategy or set up DNS.
- **L4 (TCP) load balancing with PROXY protocol v1** in front of :8888. The
  listener already parses PROXY v1 (`http_proxy_server.ex:2001-2073`, gated by
  `PROXY_PROTOCOL_ENABLED`). PROXY protocol is **required**, not optional:
  IP-based tenant auth (`authenticator.ex:149`) breaks without real client IPs.
  Note: only v1 is implemented — configure the LB accordingly (HAProxy
  `send-proxy`, not `send-proxy-v2`).
- Phoenix UI (:4000/:8080) can be balanced L4 or L7. Cookie sessions are
  self-contained (no server-side session store), and LiveView state rebuilds on
  mount, so **no sticky sessions are required** for the web UI — with one
  exception (MCP sessions, see H8). *(Revised 2026-07-18: this holds for the
  WebSocket transport only — the default longpoll fallback DOES need
  stickiness on unclustered nodes; decision is cookie stickiness on the UI
  backend. See "Web UI tier" in the round-one scope section.)*

### Why this shape

- The proxy data plane is per-connection and already nearly stateless across
  instances: auth is per-request with node-local caching, recording writes go
  to the shared DB with in-process UUIDs (no PK collisions), and WS sequence
  numbers are per-session (a session lives entirely on one node). An L4 LB
  keeps each TCP connection (CONNECT tunnel, H2 connection, WS) pinned to one
  instance for its lifetime by nature — no affinity machinery needed.
- Graceful drain already exists and is good: SIGTERM → close listener → H2
  GOAWAY / WS Close / soft-wait / force-kill, budget via
  `ALTERNERA_PROXY_SHUTDOWN_DRAIN_SECONDS` (`http_proxy_server.ex:230-263`,
  ConnectionTracker multi-phase drain). Rolling restarts = LB drains a node,
  SIGTERM, redeploy, health check green, re-enable.
- All Oban-scheduled maintenance (partition maintenance/cleanup, data cleanup,
  stuck-run cleanup, certificate expiry) is already multi-instance safe: Oban
  coordinates through the DB with leader election, so cron jobs fire once
  cluster-wide.

---

## 2. Hazard inventory (what breaks today with 2+ instances)

### Blockers — data corruption

| # | Component | Problem |
|---|-----------|---------|
| H1 | `WebSocketSessionCleanup` boot task (`application.ex:132-136`, `websocket_session_cleanup.ex`) | On boot, closes **every** `connected/connecting` WS session row in the DB (`stale_after_minutes: 0`, cutoff = now), across all tenants. Instance A booting marks instance B's live sessions closed (1006 "Stale session cleanup"). This is the log line that prompted this investigation. |
| H2 | `ConnectionCleanupWorker` boot-anchored sweep (`connection_cleanup_worker.ex:96-129`) | Closes all `inbound_connections`/`outbound_connections` rows with `disconnected_at IS NULL AND inserted_at < my_boot_time`, stamping `close_reason: "server_restart"`. Instance B's live connections were of course inserted before instance A's boot ⇒ A permanently corrupts B's live rows. The boot-time anchor is a *single-node* orphan heuristic (its docstring reasons only about same-node restarts). |
| H3 | `WebSocketSessionCleanupWorker` hourly sweep (`websocket_session_cleanup_worker.ex`) | Same close logic with a 5-minute `updated_at` staleness window, running on **every** node. An idle-but-live WS session on B gets closed by A. |
| H4 | Observatory `fail_stuck_runs/0` boot task (`test_run.ex:19-54`, invoked `application.ex:138-140`) | On boot, marks **all** `running/pending` test runs failed, no time filter. A restarting instance kills a test run executing on the other instance. The Oban `StuckRunCleanupWorker` (5min/60min timeouts, single-runner) already covers the real orphan case. |

Root cause common to H1–H3: **no table has a node/instance identifier**
(confirmed: `inbound_connections`, `outbound_connections`,
`websocket_sessions` Ash resources and all migrations — no such column).
Sweeps filter purely on status + time, so they cannot distinguish "my orphaned
rows" from "your live rows".

### Blockers — hard functional breakage

| # | Component | Problem |
|---|-----------|---------|
| H5 | System MITM CA material (`ssl/certificate_manager.ex:19-40,88-93`) | Each node generates its **own root CA** on first boot (local disk, `priv/ssl`), plus a per-node serial file. Clients trusting node A's CA get leaves signed by node B's different CA ⇒ TLS trust failures on ~half the connections. Verified: the default CA exists **only** as `priv/ssl/ca-cert.pem`/`ca-key.pem` files — no DB copy. |
| H5b ✅ FIXED | Tenant-CA serial files (`certificate_manager.ex:389-392`) | **Fixed:** signing now uses a random 128-bit `-set_serial` per leaf; the whole serial-file mechanism (files, locking, recovery, even-length repair, the sign-retry) is deleted. No issuer+serial collision across nodes, and the retry-fallback-to-system-CA bug is gone. Original: Tenant CAs *are* DB-backed (`tenant_certificates.ca_cert_pem` + `ca_key_pem_encrypted` — verified with real rows in dev), but each node materializes its own serial file initialized to `"01"`. Two nodes signing leaves from the **same** tenant CA issue certificates with identical issuer+serial — an RFC 5280 violation that Firefox hard-fails (`SEC_ERROR_REUSED_ISSUER_AND_SERIAL`). |
| H5c | Uploaded upstream-trust CAs (`accounts/ca_certificate.ex:57-69`) | The `ca_certificates` table stores only metadata + `certificate_file_path`; the PEM is written to **local disk** of the instance that handled the upload (`priv/ssl/tenants/{tenant_id}/ca_certs/`). Other instances never get the file ⇒ upstream TLS verification with that CA fails on every other node. |
| H6 | Pipeline compilation version race (`compilation_supervisor.ex:352-364`) | `get_next_version` = read-max-plus-one, and `compiled_pipeline_modules` has `unique_index(:tenant_id, :version)`. Concurrent compiles of the same tenant on two nodes ⇒ unique violation, one compile fails. Compilation is per-node, not globally serialized. |
| H7 | `RateLimitManager` persistence clobber (`rate_limit_manager.ex`) | Persisted counters keyed by tenant/traffic/window with no node dimension — two instances shutting down overwrite each other (last-writer-wins, not a sum). |
| H8 | MCP `SessionStore` (`mcp/session_store.ex:24`) | Node-local ETS sessions; an MCP session created on A is invisible on B. |

### Correctness-degrading (quotas become N×)

| # | Component | Effect with N nodes |
|---|-----------|---------------------|
| Q1 | `ConnectionAdmission` (`connection_admission.ex:243-288`) | Tenant `max_concurrent_connections` and per-IP flood caps enforced per node ⇒ effective limit ≈ N× configured. |
| Q2 | `RateLimitManager` runtime counters | Rate limits ≈ N× configured; recording↔passthrough mode flips decided independently per node (A may flip to passthrough while B keeps recording). |
| Q3 | `StreamBudget` (per-node AIMD) | Aggregate H2 stream concurrency ≈ N× budget. Benign-ish. |
| Q4 | `AuthRateLimiter` | Failed-auth budget per node; bans don't propagate. Security hardening degradation only. |

### Duplicate work / staleness (acceptable or easy)

| # | Component | Effect |
|---|-----------|--------|
| D1 | `PassthroughStatsAggregator` (`passthrough_stats_aggregator.ex`) | Per-node hourly GenServer doing rollup **and delete** of minute rows ⇒ double-count / racy deletes with 2 nodes. Should be an Oban worker like its siblings. |
| D2 | SettingsCache invalidation | Write-through only on the local node; other nodes converge via the ~60s poll. Acceptable window, or broadcast invalidation over PubSub once clustered. |
| D3 | Pipelines eval-mode ETS TTL | Other nodes pick up pipeline changes after ≤5min TTL (bytecode + active_version are DB-backed, so they do converge). PubSub invalidation already exists but is local-only until clustered. |
| D4 | `CachedApiKeyAuth`, `Authenticator` caches | Revocations stale up to TTL per node. Same as today, just per-node. |
| D6 | Test matcher caches (`:test_list_cache`, `:test_no_match_cache`, `:tests_enabled_state`) | Per-node ETS with **no TTL, no periodic reload and no cluster listener**: a mock enabled/disabled/deleted on node A is served in its OLD state by node B indefinitely — B converges only when a Test write runs on B, a NEW compiled version is activated (≤60s poll), or B restarts. The `"tests:changes"` broadcast in `system_controller.ex` has no subscribers. Surfaced (not introduced) by the 2026-08-26 local-invalidation fix, which added a per-tenant generation fence for the in-node loader race. Owed: broadcast `{:tests_changed, tenant_id}` / `{:test_enabled, tenant_id, test_id, bool}` from `TestMatcher.invalidate_for_tenant/1` and `TestsRuntime.set_test_enabled/3`, applied locally on every node (ignore self), plus a bounded TTL on the list cache as belt-and-braces. |
| D5 | LiveView monitor live tail / notifications | StreamBuffer is node-local; once nodes are clustered `StreamBuffer.ClusterRelay` forwards row-event streams to nodes with a watcher, so a monitor session on B sees traffic recorded on A. Per-node aggregates (metrics, pool, passthrough and rate-limit stats) are not relayed. DB-backed history is unaffected either way. |
| D6 | `Licensing` persistent_term snapshot | License changes need each node restarted/re-snapshotted. |

### Already safe (verified)

- Recording pipeline DB writes: UUID PKs minted in-process, per-session WS
  sequence numbers, plain inserts — no cross-instance conflicts.
- InternalAuth replay tokens: replay connects to `127.0.0.1` on the local
  listener (`replay_executor.ex:47`), so issue+consume stay on one node. Safe
  as long as replay never targets the LB VIP.
- All Oban workers (partition maintenance/cleanup, data cleanup, stuck runs,
  cert expiry): single-execution cluster-wide via the shared DB.
- Registries/ConnectionTracker/H2 holder registries: intentionally node-local,
  tracking node-local sockets. Correct as-is.
- Graceful drain, per-request proxy auth, PROXY v1 parsing: LB-ready.

---

## 3. Code changes, phased

### Phase 1 — instance identity + sweep scoping (the correctness core)

1. **Instance identity.** Introduce a stable instance identity, e.g.
   `INSTANCE_ID` env var falling back to `node()` (node names must then be
   stable across restarts of "the same" instance). Expose as
   `AlterneraProxy.InstanceIdentity.id/0`.
2. **`instance_registry` heartbeat table.** Each instance upserts a row
   (`instance_id`, `node_name`, `started_at`, `last_heartbeat_at`) every ~15s.
   An instance is *dead* when `last_heartbeat_at` is older than ~60–90s.
3. **Add `instance_id` to `inbound_connections`, `outbound_connections`,
   `websocket_sessions`** (Ash resources + `mix ash.codegen`). Writers stamp it
   at insert.
4. **Rescope the sweeps:**
   - H2 boot sweep: `WHERE instance_id = me AND disconnected_at IS NULL AND
     inserted_at < my_boot_time` — same semantics as today on one node, safe
     with N.
   - H1 boot WS cleanup: same scoping (`instance_id = me`).
   - H3 periodic WS worker: scope to own instance, **plus** a new Oban
     `OrphanSweepWorker` (every ~1min) that closes connection/session rows
     whose `instance_id` is dead per the registry — this replaces the
     "cleanup other people's mess" role globally and correctly.
   - Rows with `instance_id IS NULL` (pre-migration data): one-time backfill
     sweep, or let the orphan sweeper treat NULL-instance rows older than the
     newest cluster boot as orphaned.
5. **Delete the H4 boot task** (`fail_stuck_runs` in `application.ex`) — the
   Oban `StuckRunCleanupWorker` already handles stuck runs safely. If faster
   failover is wanted, tie run liveness to the instance registry instead.
6. **Move `PassthroughStatsAggregator` (D1) to an Oban cron worker** in the
   `:maintenance` queue, matching the other rollup jobs.

### Phase 2 — shared CA + compile serialization + clustering

7. **Certificates (H5/H5b/H5c) — concrete design.** The DB-backed pattern
   already exists end-to-end (`tenant_certificates` stores `ca_cert_pem` +
   `ca_key_pem_encrypted`, materialized to local disk on demand by
   `ensure_ca_files_on_disk`, keys via
   `CertificateHelper.encrypt/decrypt_private_key`); apply it to the two
   places where local disk is still the source of truth:
   - **System CA (H5):** add a singleton `SystemCaCertificate` resource
     (`ca_cert_pem`, `ca_key_pem_encrypted`, fingerprint). Boot logic in
     `CertificateManager.init/1`: DB row present → materialize to the existing
     `priv/ssl` paths (disk becomes pure cache); absent → take a
     `pg_advisory_xact_lock`, re-check, then **adopt an existing on-disk CA if
     one exists** (upload it to the DB — preserves already-trusted CAs on
     existing installs, and doubles as bring-your-own-CA provisioning) else
     generate and insert. Lock-race losers read the winner's row. Downstream
     consumers (`get_ca_certificate/0` download endpoint, leaf signing) keep
     reading disk paths unchanged.
   - **Random serials (H5b, fixes H5 serials too):** replace
     `openssl x509 -req -CAserial <file>` with `-set_serial 0x<hex>` from 16
     random bytes (`:crypto.strong_rand_bytes`, top bit cleared — positive,
     under the RFC 5280 20-octet limit, exceeds the CA/B-forum 64-bit entropy
     floor). Deletes the serial files, the backup file,
     `validate_and_repair_serial_file`, and the even-digit-count wedge
     workaround (`certificate_manager.ex:510`) in one move, and fixes the
     tenant-CA duplicate-serial bug across nodes.
   - **Upstream-trust CAs (H5c):** add a `certificate_pem` column to
     `ca_certificates`, write the PEM there on upload, materialize to the
     local path on first use per node (no private key involved — simplest of
     the three).
   - **Leaf certs stay node-local** (ETS + disk cache): two nodes signing
     leaves for the same host is duplicate work, not a conflict, since both
     chain to the same shared CA.
   *Shared-volume for `priv/ssl` is a workable stopgap but couples instances
   to a shared FS and still leaves the serial-file write race — DB is cleaner
   and matches existing patterns.*
8. **Pipeline compilation (H6): serialize per tenant with a Postgres advisory
   lock** (`pg_advisory_xact_lock(hash(tenant_id))`) around
   get_next_version→store, or catch the unique violation and retry with a
   fresh version. Advisory lock is simpler to reason about.
9. **Clustering:** make `DNS_CLUSTER_QUERY` a first-class deploy setting (works
   today); optionally add libcluster with a static-hosts strategy for
   fixed-VM deployments. This immediately fixes D5 (cross-node live tail /
   notifications) and lets D2/D3 invalidation broadcasts reach all nodes.
   Requires `RELEASE_DISTRIBUTION=name`, unique node names, shared cookie —
   already handled in `rel/env.sh.eex` for Fly; needs equivalents elsewhere.
10. **Health endpoint:** add an unauthenticated `GET /up` on the Phoenix
    endpoint and have it return 503 once the `:shutting_down` persistent_term
    flag is set, so the LB stops routing *before* drain starts. The proxy
    port itself gets TCP-connect checks only (it's a forward proxy, no HTTP
    surface). *(Revised 2026-07-18: DB reachability is informational only,
    NOT part of the LB health verdict — see "Production LB rollout —
    round-one scope" above.)*
11. **RateLimitManager persistence (H7):** key persisted counters by
    `instance_id` (restore = sum, or restore own rows only).

### Phase 3 — global quotas (policy decision, can ship after go-live)

12. Decide quota semantics per limiter:
    - **Option A (recommended first):** document that connection quotas and
      rate limits are **per instance**, and (optionally) divide configured
      values by instance count at the settings layer. Zero hot-path cost.
    - **Option B (later, if needed):** cluster-wide counters. For concurrent
      connections, periodic cross-node aggregation over Erlang distribution
      (each node publishes its per-tenant counts every ~1s; admission checks
      local + last-known-remote) — approximate but bounded error, no hot-path
      round-trips. Postgres/Redis counters on the hot path are **not**
      recommended for a proxy admission check.
    - MCP `SessionStore` (H8): either LB stickiness for `/mcp` routes or move
      sessions to the DB. Low volume ⇒ DB-backed is easy and robust.

### Phase 4 — deploy tooling

13. HAProxy config (TCP mode, `send-proxy` for :8888, `/up`-based HTTP checks
    for the UI backend, `on-marked-down shutdown-sessions` optional), rolling
    restart script: `drain node in LB → wait → SIGTERM → deploy → /up green →
    enable`. Keep orchestrator kill grace >
    `ALTERNERA_PROXY_SHUTDOWN_DRAIN_HOLD_SECONDS +
    ALTERNERA_PROXY_SHUTDOWN_DRAIN_SECONDS + 5s` (runtime.exs already warns).
14. Config hygiene: use `ALTERNERA_PROXY_PORT` (the `PROXY_PORT` var in
    `docker-compose.yml` does **not** configure the listener — it only feeds the
    Observatory test worker; it happens to match the 8888 default). No
    `SO_REUSEPORT` support ⇒ instances on one host need distinct ports; for
    real redundancy prefer separate hosts anyway.

---

## 4. Load balancer choice

**Recommendation: HAProxy in TCP (L4) mode** for :8888.

- Mature PROXY protocol v1 support (`send-proxy`), matching the parser we have.
- First-class drain (`set server state drain` via runtime API) for rolling
  restarts; health checks; per-backend maxconn.
- Long-lived flows (CONNECT tunnels, WS, H2) need generous
  `timeout client/server/tunnel` values.

Alternatives: nginx `stream` module (fine, weaker drain ergonomics),
Fly.io's proxy (would have to be configured to provide PROXY protocol and
SIGTERM-managed restarts — there is no Fly configuration in this tree), cloud
NLBs (AWS NLB supports PROXY v2 only ⇒ would need v2 parsing added). LB
redundancy itself: keepalived/VRRP pair, DNS round-robin, or the cloud LB's
own HA.

For the Phoenix UI, the same HAProxy can front :4000/:8080 in HTTP mode.
*(Revised 2026-07-18: enable cookie stickiness on the whole UI backend — the
default longpoll fallback in `app.js` needs it on unclustered nodes, and it
solves H8/MCP for free. See "Web UI tier" in the round-one scope section.)*

---

## 5. Shared DB vs separate DBs

**Shared, single Postgres. Not per-instance databases.**

- The DB *is* the product surface: recorded exchanges, tenants, pipelines,
  monitor history. Separate DBs would split a tenant's traffic history across
  instances depending on LB routing — the monitor/search/replay story falls
  apart.
- The shared DB is also the coordination substrate that already makes half the
  system multi-instance safe (Oban leadership, compiled-pipeline bytecode,
  settings, the proposed instance registry).
- DB scaling headroom, in order: connection pooling discipline (N instances ⇒
  N× `pool_size` connections to PG — size deliberately, consider PgBouncer),
  the existing tenant/time partitioning for the write-heavy recording tables,
  read replicas for the UI/search later. Only if a single PG truly saturates
  would tenant-sharding (each shard = its own proxy pool + DB) make sense —
  that's a different, much later project.
- Note the never-drop recording policy: with N instances the DB takes N× the
  recording write load, and a DB stall backpressures **all** instances'
  traffic. Same behavior as today, just a wider blast radius — one more reason
  DB capacity/HA (e.g. streaming replica + failover) matters more than app
  redundancy once the app is redundant.

---

## 6. Performance expectations

Honest framing: **the primary win is redundancy and zero-downtime operations,
not raw throughput on a single host.**

- The BEAM already uses all cores of one machine; two instances on one host
  mostly re-partition the same CPU. Modest possible wins on that host:
  independent listen sockets/backlogs and accept pools help under cold-CONNECT
  bursts (the measured HTTPS tail-latency case), and two smaller VMs can have
  better scheduler locality — but no SO_REUSEPORT means distinct ports, and
  the LB itself adds a hop (~tens of µs to ~ms).
- **Across hosts, scaling is roughly linear on the proxy side** because the
  data plane shares nothing per-connection; the ceiling moves to Postgres
  (recording writes) and the upstreams. H1 upstream pools are per-instance, so
  pooled-connection reuse fragments slightly (N pools of size K instead of one
  of size N×K) — usually invisible, but relevant to the pool-size-16 tuning.
- Per-node caches (auth, settings, certs, pipelines) start cold on each new
  instance; expect a brief warm-up blip after each rolling restart.

---

## 7. Suggested rollout order

1. Phase 1 (identity + sweep scoping + orphan sweeper + Oban moves) — after
   this, 2 instances against the shared dev DB is *safe*, if feature-gapped.
2. Phase 2 items 7–8 (shared CA, compile lock) — after this, 2 instances are
   *correct* for MITM + pipelines.
3. Clustering + `/up` + HAProxy (items 9–10, 13) — after this, the UX is
   whole and rolling restarts are zero-downtime.
4. Phase 3 quota policy — decide and document; implement global counters only
   if a real need shows up.

Each step is independently shippable and single-instance-compatible
(everything degrades to today's behavior when N=1).
