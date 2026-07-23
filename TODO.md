# TODO List
- [-] Add support for partition by day and by month
  - [ ] Test day partitioning
  - [ ] Test month partitioning
- [x] Suppress Sobelow false positives via `.sobelow-conf` (set threshold/exit to medium, ignore Config.CSP/HTTPS — CSP via custom `PutCspHeaders` plug, HTTPS via `force_ssl` in runtime.exs; inline `# sobelow_skip` for `CertificateController.download/2` config-driven path)
- [x] Gate variables behind `:variables` licensing flag — Variables tab + tab content in tenant show, Environment selector in test editor, scenarios environment selector, all 5 MCP actions (`list_variables`, `get_variable`, `create_variable`, `update_variable`, `delete_variable`), and `Variable` Ash resource policies for JSON:API. New `ReactiveProxy.Policies.FeatureEnabled` reusable check.
- [ ] When navigation to a "modal", for example show Test Execution, then the return to takes us to the correct view, but the expanded rows are no longer expanded. And in /search the result list is empty
- [ ] Give `performance_metric_snapshots.id` a DB-level UUIDv7 default (proper migration)
  - Now: column keeps its `gen_random_uuid()` (v4) default; the app supplies a `Uniq.UUID.uuid7()` id in `create_tenant_snapshot` (`uuid_primary_key :id, writable?: true`). Done migration-free to avoid altering the shared worktree dev DB.
  - Why: `for_tenant_in_range` filters `id` against UUIDv7 time bounds, so the id MUST be v7. A DB-level `uuid_generate_v7()` default hardens this against any future insert path that bypasses Ash (and lets us drop the explicit id + `writable?`), switching to `uuid_v7_primary_key :id`.
  - When: do it in a real production codegen cycle (`mix ash.codegen`), NOT `--dev` on the shared dev DB. Verify the `uuid_generate_v7()` Postgres function exists before applying.
- [ ] Add an "HTTP/2 Connection Acquire" latency tile to the Live Monitor Metrics tab
  - Context: the Latency Metrics section has "HTTP/1.1 Pool Checkout" (NimblePool connection acquire) but no H2 equivalent, because H2 multiplexes streams over one held connection (`H2ConnectionHolder`) — there's no per-request pool checkout.
  - What: emit a telemetry duration for acquiring/establishing a holder connection (and/or opening a stream) on the streaming H2 path, aggregate it in `PerformanceMetrics`, and render a tile next to Pool Checkout. Different concept from H1 checkout — it's connection establishment + stream open, not per-request pool acquisition.
  - Note: the legacy outbound H2 connect metrics were removed with the dead Mint-pool dashboard sections, so this is net-new instrumentation on the holder path.
- [x] In load and system test send http headers to tell the test name or load test scenario other settings
- [ ] H2→H1 bridge request-body throughput floor (slow-drip / R.U.D.Y. hardening)
  - Context: `H2ToH1Translator.loop_request_body` now uses an idle-since-last-progress deadline (top-of-loop `remaining <= 0` check; empty-DATA no-op frames no longer advance it), closing the zero-effort empty-frame drip. This bounds the IDLE gap between progress, NOT total upload time.
  - Remaining gap: a client dripping 1 real byte just under each idle window can still hold an H1 holder stream open indefinitely. This matches nginx's baseline (`client_body_timeout` is idle-only); the recognized defense is a minimum data rate — Apache `mod_reqtimeout` `body=…,MinRate=N` (typ. ~500 B/s).
  - Decision needed (deferred): throughput floor (min bytes/sec over a window) vs. a generous absolute duration cap. Prefer the floor — Envoy leaves its total `request_timeout` OFF by default precisely because a hard cap breaks legitimate streaming/large uploads. Needs a tunable (e.g. per-tenant min-rate) + a chosen value.
  - Also mirror the fix into the H1→H1 path (`H1PoolForwarder.prebuffer_request_body`), which has a milder version of the same exposure (bounded there by Content-Length / the inspection-buffer cap).
- [ ] Change to username instead of email login
- [ ] Add health-check endpoint
- [ ] Cant delete tenants
## UI/Frontend
- [ ] Manually test body transformers
- [x] Unify style for hover over collapsed views — added global `button { cursor: pointer }` rule in `assets/css/app.css` (Tailwind v4 preflight leaves buttons with default cursor)
- [ ] Improve the diff and UI for test staleness. And make this an optional feature
- [ ] Add Role/Flag: Allow user to see masked data. Should also control what API/MCP users can see
- [ ] In the instructions regarding install cert, make the examples use the current active cert.
### High Priority

### Search & Monitoring

### Components & Code Quality
- [ ] Clean up README 
- [ ] Verify installation steps in README

### Settings & Configuration

### Test Labels & Organization

### User Management & Admin
- [ ] Manually test the invite flow end-to-end (add member, receive email, set password, login)
- [ ] Can we make the send email part of users a configurable option?

## Proxy/Backend

### Performance & Scalability

### Features
- [ ] Record exchange disposition for client-abandoned/aborted exchanges. `status_code` stays whatever upstream actually said (nullable — null if the head never arrived), plus new fields: `disposition` (`:delivered` | `:client_aborted` | `:upstream_aborted` | `:proxy_error`), `abort_phase` (`:request_body` | `:awaiting_response_head` | `:response_body`, nil when delivered), and delivered-bytes vs advertised (content-length). It's the only shape that would have let us read `019e9cf4-f069` (page-11 attempt 1, 2026-06-06) at a glance: "200, 7.9 MB advertised, 0 delivered, client aborted while awaiting head." Today that row records as a plain 200 with 0 bytes — indistinguishable from a real empty 200. Bonus: lets latency percentiles/UI exclude aborted exchanges (its 41 s "response time" was time-until-a-head-nobody-waited-for). Prior art: HAProxy termination flags / Envoy response flags (not nginx-style fake 499 in `status_code`, which destroys the real upstream status).
- [x] (Cleanup) Removed dead `MintHttp2Pool` `:pool_info`/`:data_sent`/`:streaming_pool_info`/`:inline_pool_info` flow-control machinery + stale comments from `http_proxy_server.ex` (commit `a76117b1`). No-behaviour-change — branches were inert; holder does its own flow control.
  - [ ] (Follow-up audit) The RELATED legacy-pool-monitor machinery may also be dead: `pool_pid` loop_state field (~8049, set but never read), `:http2_pool_pid` / `:http2_pool_monitor_ref` process-dict keys (~8034/8035), and the `{:DOWN, ...}` pool-monitor handling. Verify whether `do_http2_request_async` still sets `:http2_pool_monitor_ref` (the StreamingHttpAdapter path reportedly does not) before removing — if the monitor is never armed, the whole DOWN path is dead too.
- [ ] (PR #63 review, low-sev — left open as tracked) `h1_connection_pool.ex:~50` — `acquire/5` returns a pool pid via `Registry.lookup`, then `transaction/3` does `NimblePool.checkout!` as a separate step. If `stop_tenant/1` tears the pool down in that window, `checkout!` exits `{:noproc,_}`. Handled gracefully today (clean 502 / RST_STREAM, no crash), so low priority. Fix if it recurs: one-shot re-acquire+retry on `:noproc` in `do_transaction`.
- [ ] (PR #63 review, low-sev — left open as tracked) `streaming_http_adapter.ex:~237` — the H2 response drainer is a bare `spawn/1`, not `spawn_monitor`. If it crashes before sending `{:http2_completion, ref, result}` (e.g. `H2ConnectionHolder.open_stream/3` exits), the caller in `do_realtime_streaming_loop` doesn't get a DOWN — but it IS bounded by the `read_timeout_ms` (30s) `after` clause, so it degrades fail-fast to a 30s timeout rather than hanging. Optional fix: `spawn_monitor` + a `{:DOWN, ...}` branch that synthesizes `{:error, {:drainer_down, reason}}`.
- [ ] (PR #63 review, low-sev — left open as tracked) `h2_to_h1_translator.ex:~86` — `start/4` runs synchronously on the H2HolderCodec receive loop and waits `receive … after 1_000` for the spawned child's `:ready`. Normal-case window is sub-ms (child's first act is to reply), but under severe scheduler starvation it can stall the codec (head-of-line block for other streams) up to 1s. Optional fix: async startup — child sends a stream-id-tagged `{:bridge_ready, sid, handle}` handled in the codec's main loop, dropping the synchronous `receive/after`.
### Database
- [ ] Migrate Observatory tables (test_runs, test_results, performance_metrics) to UUIDv7 — currently use random UUIDs so `LimitDefaultDateRange` can't apply time-based filtering. Need UUIDv7 IDs to enable partition pruning and time-range queries like the traffic tables.
- [ ] Fix misleading `http_exchanges` protocol column naming. `protocol_version` is NOT a generic "request/response version" (as its description in `http_exchange.ex:712` claims) — on the streaming path it's assigned the **upstream** protocol (`streaming/recording.ex:430,451` → `protocol_version: upstream_protocol`), paired with `client_protocol` (the inbound side, `recording.ex:394`). The Observatory "Protocol Flow" line reads them as exactly that Client→Upstream pair. Rename the column to `upstream_protocol` to mirror `client_protocol`, and fix the schema description. Before relying on it, verify the legacy `http_proxy_server.ex` recording path stamps it with the same "upstream" meaning (not the request's HTTP version) — possible cross-path inconsistency.
  - ~~Related: remove the redundant/incoherent `forwarding_mode` field~~ **DONE (2026-05-29)** — attribute + Postgres column dropped (`20260529093008_drop_forwarding_mode`), all writers removed, Observatory now derives topology in `protocol_flow/1`, ~13 system tests + 1 unit test updated. Mock is NOT derivable from protocols (records `protocol_version "HTTP/1.1"` like a real forward) — the reliable mock signal is `test_executed`/`executed_test_id`. See `docs/FORWARDING_MODE_CLEANUP_PLAN.md`. The `protocol_version → upstream_protocol` rename above is the remaining (held) follow-up.

## Testing Infrastructure
- [ ] Fix pre-existing `mix test --only integration` failures (40 failures / 193 tests as of 2026-05-31, HEAD `8b2f6701`). None relate to feature 024 — all are stale tests / DB-partition infra in the shared dev DB. `port_routing_test.exs` (the only 024-touched integration test) passes 8/8.
  - **Stale schema reference:** `connection_partition_test.exs:314` inserts `scheme: "https"` into `outbound_connections`, but migration `20260208075139` renamed the column `scheme` → `connection_type`. Update the test to `connection_type`.
  - ~~**Orphaned legacy-retirement tests:**~~ **DONE (2026-05-31)** — commit `41b82e89` (Phase E, T072+T077) deleted `MintPoolHttpClient` and `HttpClientAdapter` but left their test files behind (caused all 12 `--only network` failures + 9 integration failures). Deleted `mint_pool_http_client_test.exs`, `mint_basic_test.exs`, `ssl_verification_test.exs` (cert-verifier behavior stays covered by `test/unit/ssl/certificate_verifier_test.exs` + `certificate_error_test.exs`); fixed the stale `MintPoolHttpClient` comment in `pool_recreation_test.exs`. `--only network` now 0 failures.
  - **DONE (2026-05-31):** Renamed the 36 `byte_faithful_*` system tests → `streaming_*` (folded into the existing `streaming_*` convention; `:byte_faithful`/`:byte_faithful_h2` moduletags → `:streaming`; helper `ByteFaithfulHelper` → `StreamingRawUpstreamHelper` in `streaming_raw_upstream_helper.ex`). These are living byte-fidelity tests, not orphans. Awkward case `byte_faithful_streaming_test` → `streaming_large_upload_test`. NOT touched: load_test `byte_faithful` mode/helper, `scripts/tag_byte_faithful_incompatible.exs`, `docs/BYTE_FAITHFUL_FORWARDING.md`, and historical `*_forward.ex` comments.
  - **Partition setup:** ~20 MatchError + many `check_violation` (`no partition of relation "..._tenant_X" found for row`) — ad-hoc test tenants don't get their sub-partitions created. Investigate the test helper that should pre-create tenant partitions.

## Code Quality & Refactoring
- [ ] Can we start fresh with one migration?

## Database

## Maybe/Future Ideas
Ideas and features that might be worth exploring but aren't committed yet:

- [ ] Replace regex-over-diff field/element extraction in `IgnoreRuleMatcher` with a real parser per side (Jason for JSON, Saxy/SweetXml for XML) and do a structural comparison. Current approach depends on `Jason.encode!(pretty: true)` indentation conventions and a hand-rolled XML tag-stack walker over the diff text — robust enough for typical responses but brittle for unusual whitespace, deeply nested structures, or atypical XML formatting.
- [ ] Can we allow multiple actions in command-k? Probably a bad idea :-)
- [ ] Show in the scenario view that the verify steps is async(We also need to change back to use async verify steps)
- [ ] Should we remove "simple search" from search and add support for more "data sources" instead? For example we can have "Search HTTP", "Search WebSockets", "Search SSL Errors", "Search Passthrough Traffic" etc. Each one of them would have the same search form but different data source and maybe some different filters. Can we even support multiple data sources in the same search?
- [ ] Not happy with the Metrics implementation, we need to rethink it
- [ ] Should we use the Action button in all tables that have "actions"?
- [ ] Can we support choosing columns to display in tables? (Per user setting)
  - If we do this we also need to change the query's for the tables to only select the columns we need to display, otherwise we are fetching a lot of data we dont need
- [ ] Should spies have request assertions?
- [ ] Move Applied rules to "Rules" tab?
- [-] Implement HTTP/2 CONNECT method support (RFC 7540 Section 8.3) - see docs/HTTP2_CONNECT_IMPLEMENTATION_PLAN.md
  - In progress on branch `feature/http2-connect`
  - Authentication, intercept/passthrough modes, and traffic recording implemented
- [ ] Add support for "sampling" during high load - e.g. only record 1 in N requests when load is high

- [ ] Add auth info to each exchange and save it in the database. The idea is that we should see the auth and then "connection" path. Did we originate from CONNECT or CONNECT h/2
- [ ] When scaling to more pools we should create new pools asynchronously so that we don't block the main process, -- Not sure about this
- [ ] Add auto shrink/grow of pool based on max number of "ports" per tenant. 
- [ ] Add per host(per tenant) pool settings
- [ ] Should we listen to multiple ports that only allow http, https or https/2?
  - 8888 All protocols
  - 8887 https only
  - 8886 http only
  - 8885 https/2 only
- [ ] Add "Simulator" feature to /tests. The idea is to have a way to simulate traffic based on recorded exchanges. So you can replay traffic to a target system based on recorded exchanges. Or maybe we have to use use Probes
- [x] **XPath Namespace Wildcard Support**: Auto-convert `/*:element` and `//*:element` to `/*[local-name()='element']` in `ReactiveProxy.XPathUtils.normalize_namespace_wildcards/1`, wired into `TestMatcher` and tests editor
- [ ] Should we combine the search and monitor page?
- [ ] Add support for mTLS authentication?
- [ ] Create a local proxy forwarder app that can be used to forward and authenticate and encrypt http requests to the proxy in the cloud. This app should be easy to deploy and use. Maybe we should write it in go or rust?
- [ ] Add an admin dashboard with stats and graphs
- [ ] Remove app level certificate and use per tenant certificates only
- [ ] Create rule form exchange, similar to create test from exchange
- [ ] Investigate: RFC 8441 "Bootstrapping WebSockets with HTTP/2"
- [ ] **Size-based data cleanup**: Implement `enforce_storage_limits` in DataCleanupWorker to delete oldest records when tenant exceeds `max_http_exchanges_storage_mb` or `max_websocket_messages_storage_mb` limits (FIFO deletion)
- [ ] Support for large file uploads/downloads in Probes and Tests (streaming, multipart/form-data)
- [ ] Should we support http/2 for our outbound connections in Probes and Tests?

## Known Issues


# Completed Items

- [x] HTTP trailer forwarding — proxy currently drops trailers silently. See `docs/HTTP_TRAILER_SUPPORT.md` for full implementation plan
- [x] Graceful proxy shutdown — currently `spawn`ed connection handler processes are orphaned on shutdown (no close frames sent to WebSocket clients, no drain period for in-flight HTTP requests). `HttpProxyServer.terminate/2` should signal active connections via `ConnectionTracker`, wait up to N seconds for them to finish, then force-close.
- [x] Add tenant settings to enable/disable auto-mock headers (CREATE, UPDATE, DELETE separately)
- [x] Sort on timestamp in /search only works once (clicking the column header again does not toggle sort direction)
- [x] Add Tree view (organize by labels) to Rules page, same as Tests
- [x] Change `execution_duration_ms` to microseconds for consistency with other timing fields (response_time_us, proxy_overhead_us, etc.)
- [x] Import: resolve `body_ref` references (e.g. `%{"body_ref" => "sha256:abc..."}`) against the archive's `bodies` map in `Importer.build_test_response_params`
- [x] When creating/update mocks/spies using http header, add support for setting the delay based on real response time
- [x] Should we merge Mocks and Spies to one view in Tests?
- [x] Add `labels` map attribute to Test resource + migration
- [x] Auto-label from `reactive-proxy-*` headers during auto-mock creation
- [x] Support `REACTIVE-PROXY-TEST-LABELS` header for extra labels
- [x] WebSocket permessage-deflate compression passthrough — plumbing exists but disabled because the proxy uses a single shared `Mint.WebSocket` state for both directions. Needs per-direction WebSocket states in `websocket_handler.ex`
- [x] Make API and MCP support "complete" All features that is present in the UI should be accessible via API
- [x] Proxy doesn't record exchanges for connection-level upstream failures — client gets 502/503 but no exchange is saved to the database
- [x] Chunked body streaming fails for chunks > 64KB over HTTP/2 — `stream_body_chunk` exceeds the flow control window (65,535 bytes)
- [x] Upgrade to PostgreSQL 18 and start using native UUIDv7 (`uuidv7()`) for http_exchanges IDs
  - PG 18 has built-in `uuidv7()` - time-ordered UUIDs that encode a millisecond timestamp
  - Enables partitioning directly on the UUID column (PK becomes `(tenant_id, id)` instead of `(tenant_id, requested_at, id)`)
  - Single ID lookup gives automatic partition pruning (no need for separate `requested_at` filter)
  - `requested_at` stays as a display column, just not in the partition key
  - See: https://minervadb.xyz/uuidv7-and-time-based-partitioning-in-postgresql-18/
- [x] Remove Experimental notice for http2
- [x] The proxy overhead seams to high for my local tenant
- [x] Investigate solution for helping user to install certificates
- [x] Should we add "same as inbound" option for http2 outbound support?
- [x] Should we add "http/2" only for inbound Protocol?
- [x] Investigate per-tenant `inbound_http2_max_concurrent_streams` enforcement. The setting exists in the UI but Http2Handler doesn't read it — needs investigation into the right integration point and interaction with stream budget, upstream mirroring, etc.
- [x] Drop `proxy_user_id` index on http_exchanges — bound `fetch_proxy_user_stats/1` to last 7 days so PK handles it, then drop `http_exchanges_default_partition_proxy_user_stats_idx` (saves write amplification on every INSERT)
- [x] Remove required `tenant_id` from `ApiKey` (currently kept to avoid breaking shared DB)
- [x] Make `user_id` required on `ApiKey` (currently optional)
- [x] Should we support a MCP user that is super admin and can access all tenants?
- [x] Add support for controlling, per tenant, what protocols should be supported. http1, https1, http2, https2
- [x] The or filter | and , in the filter does not work for all columns. Should we drop the support, since we now have Advanced Search
- [x] Unify the location of time range
- [x] Add support for Roles for the API and the MCP users
- [x] Find solid solution for keyboard shortcuts, how we can use the UI without a mouse
- [x] Add remote server support for system_test and load_test (see docs/REMOTE_TESTING_SUPPORT.md)
  - Phase 1: Make host/port configurable via environment variables (2-4 hours)
  - Phase 2-4: Replace IP-based tenant ID with header-based, RPC with HTTP API, direct DB with API calls (1-2 days)
  - Current blockers: IP-based tenant identification (127.0.0.3/4/5), RPC configuration, direct database access
  - Decision needed: Just custom ports (Phase 1) or full remote support (Phases 1-4)?
- [x] Rename "Monitoring" to "Live" or "Live Monitor", renamed to Live but only the tab name
- [x] Single-process CONNECT tunnel — reduce 3 processes per tunnel to 1 (see `docs/SINGLE_PROCESS_TUNNEL.md`)
-  - At 2000 concurrent tunnels: 6000 → 2000 processes, expected overhead drop from 43% to ~10-15%
- [x] Remove keyboard shortcuts for the navigation between tabs/views
- [x] Wire TLS certificate verification into all outbound connection paths (see `tasks/prd-tls-verification-wiring.md`)
  - WebSocket handler, HTTP/1.1 pool, HTTP/2 pool all use CertificateVerifier; fallbacks return 502
  - System tests: websocket_tls_verification_test.exs, tls_verification_test.exs, tls_verification_502_test.exs
- [x] Review auth process for all protocols (HTTP/1.1, HTTP/2, CONNECT, WebSocket) - ensure body is never read before authentication
  - **HTTP/1.1**: SECURE - Body deferred as `{:deferred, body_buffer}`, auth at line 1521, body read at line 1574 (after auth)
  - **CONNECT**: SECURE - No body in CONNECT request, auth at line 1521, tunnel established after auth
  - **HTTP/1.1 inside SSL tunnel**: SECURE - Connection already authenticated via CONNECT, body read as part of `parse_ssl_request`
  - **HTTP/2 via ALPN (h2 over TLS)**: SECURE - Connection-level auth from CONNECT, `user_id`/`auth_info` passed to Http2Handler
  - **HTTP/2 cleartext prior knowledge (h2c direct)**: Body buffered before auth - `user_id=nil, auth_info=%{}` passed to handler, DATA frames accumulated in memory, auth only at `process_http2_request_sync` (line 2992) after END_STREAM. Mitigated by flow control (65KB initial window per stream)
  - **HTTP/2 via h2c upgrade**: SECURE - Auth already happened in HTTP/1.1 flow before upgrade
  - **WebSocket**: SECURE - Uses HTTP/1.1 auth flow, upgrade checked after auth
- [x]  For http2-http1 there is no inbound connection recorded on the exchange
- [x] Record and show system test error in Observatory
- [x] When i use the proxy in maven it fails with downloading, not sure what goes wrong
- [x] Add notification when a API key is about to expire
- [x] Add record fields for domain/host action buttons in the tables, similar to "Ignore host" or "Add to mock"
- [x] Clean up test scripts
- [x] Rename recorded trafic to "HTTP"
  - [-] Did just the UI tab
- [x] Add notification for when root certificate is about to expire
  - We might have to introduce persistent notifications for this, since the user might not be on the UI when the notification is relevant 
  - Should we have view in the UI that shows all notifications?
- [x] In show tenant we should use the same layout for tables and button as in other places
- [x] In connections tab can we show a "fake timer" that shows how long the connection has been open? We only update the timer when the connection is closed
- [x] The Edit mock ui redraws and focus jumps
- [x] Add support for generating certificates for domains. That is to do it in the UI before receiving a request for that domain. Support *.domain.com
- [x] Verify that generated certificates use the same expiration date as its root certificate
  - Domain certs now inherit their signing CA's expiry date instead of hardcoded 365 days
- [x] Add support per proxy user to select version of the rules and tests to use, so we can have different versions of the rules/tests for different users
- [x] Use the same terms for type/scheme/protocol everywhere in connections. We also have icons/badges for the different types, use em 
- [x] Should we record the connections in the proxy? So we can store ssl info, track connection reuse etc.
- [x] Should we record pass through connections? So a third type of connections

- [x] SSL errors now linked to inbound connections — `record_client_handshake_error` records an inbound connection before the cert error, and upstream cert errors already flow via `auth_info`
- [x] Does our mock support http/https and http/2? - Yes
- [x] Add visual indicator when expanding rows in tables, some times its slow to load the details
- [x] In mocks we have Methods twice, one in the top and one in the conditions
- [-] Should Processes such as StreamBuffer,RoutingRuleEngine be per tenant? - see docs/PER_TENANT_PROCESS_ANALYSIS.md
  - StreamBuffer already per-tenant via dynamic buffers
  - RoutingRuleEngine uses ETS key scoping, hot path bypasses GenServer
  - Consider per-tenant for: RateLimitManager, ConnectionAdmission, SettingsCache
  We fixed tenant support for RateLimitManager and SettingsCache and ConnectionAdmission. 
  But we did not create per-tenant processes for them.
- [x] We don't support different Tenants per Browser tab
- [x] Integration test "Different HTTP methods" fails - PUT/PATCH requests fail with "socket closed" after successful POST in rapid succession using Req's connection pooling. Individual requests work fine. Likely an edge case with Req's connection reuse behavior (10/11 tests passing - 91%)
- [x] Remove Req dependency from the proxy and dont use Req structs in the proxy
- [x] There is GenServer bottleneck in the interpreted rules engine
- [x] Can we support resizeable columns in the tables? (Per user setting)
- [x] Create a new system test suite for e2e tests
- [x] Create a test solution for verifying the authentication and authorization flows
   - Authentication:
     - [x] Proxy (system_test/proxy_authentication_test.exs)
     - [x] API key (system_test/api_key_authentication_test.exs)
     - [x] MCP (system_test/mcp_authentication_test.exs)
     - [-] UI (requires browser/Wallaby - skip for now)
   - Authorization:
     - [x] Proxy (system_test/proxy_authorization_test.exs)
     - [x] API key (system_test/api_key_authorization_test.exs)
     - [x] MCP (system_test/mcp_authorization_test.exs)
- [x] "Organization Settings" tab in show tenant view renamed to "Settings"
- [x] Refactor config files (dev.exs/runtime.exs) - see docs/CONFIG_REFACTORING_PLAN.md
  - Added :proxy_defaults to config.exs as single source of truth
  - runtime.exs now only sets config when env var is explicitly provided
  - Removed duplicate proxy/inbound/outbound from dev.exs
  - All code now uses fallback chain: env var -> proxy_defaults -> hardcoded default
- [x] What happens/shows in exchange details when we delete associated Rules or Tests
- [x] Add load test for passthrough mode, both http and https
- [x] HTTP/2 outbound flow control for large request bodies (>64KB) - buffers chunks when window exhausted, flushes on WINDOW_UPDATE
- [x] Add all http methods to our load tests
- [x] Periodic clean up of old partitions in the database does not run
- [x] Make metrics a feature flag 
- [x] Analyze why we are using so much CPU when idle
- [x] Is it to aggressive to hibernate the live view on "not visible"? Maybe add a delay?
- [x] Add action to remove host from ignore list in passthrough table 
- [x] Debug.log does not work correctly
- [x] Large messages in websockets should be save to different folder then http messages
- [x] Add force/apply now to Tenant pool config changes
- [x] Investigate table partitioning for traffic data tables (exchanges, websocket messages)
- [x] Investigate if HTTP/2 pool needs idle timeout (MintHttp2Pool uses gen_statem, has :last_used_at but no cleanup)
  - Added 60-second idle timeout for connections with no active requests
  - Added `connected_read_only` state for graceful GOAWAY handling (like Finch)
  - Added state transition checks after processing responses to detect GOAWAY
- [x] Insert trafic in batches instead of one by one
- [x] When changing tabs or app we lost the "expanded row" state
- [x] Per-tenant pool tuning settings - see docs/PER_TENANT_POOL_TUNING_PLAN.md
  - Allow superusers to tune http1_pool_size, http2_max_connections_per_host, etc. per tenant
  - Graceful pool recreation when settings change
- [x] Rename "Data" tab to "Storage"
- [x] Http/2 support is still not fully working - It works better now, currently no known issues 
- [x] Why do we have authorize?: false all over the place? docs/AUTHORIZATION_PATTERN.md
- [x] Add support for Compiling Mocks and Tests, similar to what we have for Rules
- [x] Add more graphs to "Timeline", for example response status codes over time, response time over time, size over time etc.
- [x] Add cleanup interval setting for DataCleanupWorker per tenant
- [x] Investigate live view memory usage, it seems too high - GC is lazy, when it runs memory usage drops significantly
- [x] The header and query param filters in the monitor page are not working
- [x] User invite flow now uses password reset tokens - invites work correctly and users can set their own password
- [x] Resend invite link uses password reset flow with invite-specific email messaging
- [x] Download all domain certificates bundle for a tenant
- [x] Add more stats to the monitor page
- [x] The pagination in recorded traffic is broken - Fixed: Added missing `target={@myself}` to reactive_pagination component
- [x] Remove Req dependency - Note: Req is still used in probe_executor.ex and Req structs (Response, TransportError, HTTPError) are used as interchange formats. Consider creating custom structs if full removal is needed.
- [x] Match Rules/Mocks on client ip address
- [x] Add timeline view to the search page. So you can see the traffic over time in a graph
- [x] Add support running request again in the UI -- Sort of via Probe
- [x] Create reusable components for the filters
- [x] The new Mock button is in the filters section, it should be more visible since filters can be collapsed
- [x] Rules filters are not collapsible
-  [x] Add tab for executions in /tests
- [x] The Copy test ID in the Tests page(details and edit) is not working
- [x] Add support for ESC key to close modals
- [x] Add clean up of old execution results for tests
- [x] Add "Add to Scenario" button in Probe, Mock and Assert details view
-  [x] Log rotation, we can have too large log files
- [x] It looks like we dont decompress gzip content when saving request/response bodies, see 4d6ca712-b9e6-46a5-857e-d6430aaad0a3
  - ✅ Implemented streaming gzip/deflate decompression using Erlang's :zlib module
  - ✅ Added content-encoding detection in HTTP/1.1 and HTTP/2 handlers
  - ✅ Response bodies are now stored decompressed with `response_body_decompressed: true` flag
- [x] The Exchange tables does not flex well on smaller screens. The same goes for the details view
- [x] In Rules there is an error indicator next to the Compile button even if there is no error - Changed to "Last compile failed" for clarity
- [x] Unify button colors, make all blue for "save" and confirm actions, red icon for inline delete actions, red background for major destructive buttons, gray for neutral actions
- [x] Different colors on the Mock and Assert labels in the Tests page (Mock=purple, Assert=yellow)
- [x] Add clear filters button to the collapse filter section
- [x] Remove priority for Probe
- [x] HTTP Method is duplicated in then Probe form
- [x] Indicate in the tests tables it the last execution failed or succeeded
- [x] We need support for sensitive headers in the Tests page when creating mocks and asserts
- [x] Add version naming for compiled rules - Users can name versions during compilation
- [x] Add version deletion support - Delete compiled rule versions from UI
- [x] Separate version select/activate in Rules - Browse versions without affecting rule evaluation
- [x] Fix TenantRequired compilation error - Added tenant option to Ash queries
- [x] Fix rules_metadata inspect truncation - Added limit: :infinity to prevent `...` in generated code
- [x] The Created and Last Logged in columns in the Users page does not work
- [x] The Created column in the Tenants page does not work
- [x] Add sort to the none live tables
- [x] Add a unified search input and use that all over the place. Then have a "Show advanced search" link that shows you to the advanced search page
- [x] Investigate search performance and possibly redesign the table structure
- [x] We have a lot of similar code in search and monitor, can we reuse it somehow
- [x] Drop deprecated mocks table from database (replaced by tests table)
- [x] The logic for searching should be shared between the Search and the MCP tool
- [x] The include/exclude buttons in Exchange details should not be visible in the monitor page or in the "simple search" mode
- [x] When we have a custom date range in the monitor page, we should filter the broadcasted messages to only show messages in that range
- [x] Fix styling login page
- [x] Unify statistics UI element and add collapse feature, save the state as a query param and apply it to all pages, create a component for it
- [x] Add default values for mask parameters in settings page with "Load Defaults" button
  - Added Settings.Defaults module with configurable defaults from config.exs
  - Includes common mask headers (authorization, cookie, x-api-key, etc.)
  - Includes common mask query params (token, api_key, password, etc.)
  - Includes common mask body patterns (password, secret, OAuth patterns)
  - "Load Defaults" button populates form without saving (user can review and Save/Cancel)
- [x] Add some sort of rate limiting to the Proxy
- [x] Add fallback to pass through mode if the proxy is receiving too many requests
- [x] Integration tests failing - Fixed HTTP keep-alive issues (10/11 tests passing)
  - Added keep-alive loops in passthrough handler
  - Fixed streamed response detection to use headers_sent flag
  - Fixed empty response bodies for buffered responses
  - Updated test error messages to match actual format
- [x] Response bodies >64KB were truncated - Fixed streaming threshold from 1MB to 64KB
- [x] Rules does not work in "Record Selected" mode, only in "Record All" mode - Fixed by refactoring to apply routing rules BEFORE checking recording mode
- [x] The exchangeId/reqeustId in the broadcasted message is not correct, it is the temp id created on request, not the real id created when saving the response
- [X] The http/2 support for client requests is not fully working
- [x] Add support for clean up old data
- [x] We should support chunked responses from the proxy
- [x] Add some sort of rate limiting to the UI
- [x] Fix filters for broadcasted messages - headers and query_params now included in :new_request broadcast ✅
  - Note: Body filters still require complete exchange (performance consideration)
- [x] Fix pagination + streaming conflict for ALL tabs - messages now only stream on page 1, notification shown on other pages ✅
  - ✅ Recorded Traffic tab
  - ✅ WebSocket Sessions tab
  - ✅ WebSocket Messages tab
  - ✅ SSL Errors tab
  - ✅ Passthrough Traffic tab
  - ✅ Applied Rules tab

- [x] Can we use the table component when creating our custom request/response view?
- [x] Clean up and remove unused code
- [x] Use module attributes for the common settings
- [x] When a user enables "Enable permanent data redaction" we should show the input fields for the redaction parameters immediately, not after save settings and reload
- [x] Create new api key is broken
- [x] The proxy authentication is not showing up in the UI if there is proxy authentication created
- [x] We have client_expanded_row and expand_row event handlers, do we need both
- [x] Add support to MCP to get/download large payloads/files (if possible)
- [x] JsonFormatter is not a component - Moved from components/ to lib/reactive_proxy_web/ as a utility module
- [x] Add support for showing ssl error messages in the UI
- [x] Show when bypass/proxy mode gets triggered in the UI
- [x] Add support for allow/block lists for url to save large payloads for
- [x] When a ssl termination fails we should save a response with status 0 or at least something to indicate that we changed to a "tunnel" mode
- [x] Add json and xml prettify to the UI in expanded view
- [x] Add or use both Request timestamp and Response timestamp in the UI
- [x] Add support for searching in all text fields. That is request url, request body, response body, request headers, response headers, method, status code, etc.
- [x] Make components for the table view and request/response view
- [x] Add support for http2
- [x] Should we save the query params and headers as text or json?
- [x] Add Redact support
- [x] Investigate parameters to the datamasker, cant we just read all the setting in the DataMasker module?
- [x] Check if we have a truncated column in the database, if so we should not display it in the UI and expose it in the MCP tool
- [x] Make app multitenant
- [x] Support for proxy authentication
- [x] Can/Do we support socket reuse so that the we dont have to authenticate the socket for every request?
- [x] Rename simple_server to something more descriptive
- [x] Investigate select queries on receiving requests/responses
- [x] When LiveView is rendering the table in /monitor it should not load the details of the request/response. Only the content of the table. The details should be loaded when the user clicks on a row.
- [x] Don't insert on request, only on response. But keep the broadcast on request.
- [x] The top part of the UI should be fixed when scrolling -- No its good enough that we have the notifications fixed
- [x] Maybe even log all the bypass requests/responses?
- [x] The flash need to be more visible in the UI
- [x] Add action menu on the details view for "Add to mock" "Ignore host" ...
- [x] There should be a visual difference between the header and the hover state of the table
- [x] Rename "Monitor" to "Live Monitor" or "Live Traffic" or "Live"
- [x] Review how we log errors, a lot of the errors aren't logged at all
- [x] Add button under Tenants to delete all Exchanges/requests/Responses for a tenant
- [x] Rename to Reactive Proxy? Or Active Proxy? Tag line (Inspect • Assert • Mock • Simulate)
- [x] Raw/prettify toggle is not working
- [x] Change to async for the proxy request/response recordings
- [x] Can we have different certificates for different tenants?
- [x] Use different folders for saving data for different tenants
- [x] Flip the order so that default is not to record request/response body
- [x] Flip the order so that default is not to save large payloads
- [x] We need to add passthrough/bypass logging or aggregate stats to the UI
- [x] Make sure that we dont silently drop errors
- [x] Add regex-based body filtering for data masking
  - ✅ Added mask_body_patterns field to Settings schema
  - ✅ Implemented regex pattern matching in DataMasker module
  - ✅ Added UI for configuring regex patterns in settings page
  - ✅ Applied masking to all body displays (request/response, collapsible and modal views)
  - ✅ Protected search functionality from searching on masked body content
  - ✅ Supports patterns like `client_secret=[^&\s]+` for OAuth and `"password":\s*"[^"]*"` for JSON
