# TODO List
- [ ] Verify that all fields are searchable in Advanced Search(Ex the new Outcome field and maybe the relation to connections)
- [ ] Investigate whether the recording queues should be per tenant
  - Today the recording pipeline batches ALL tenants' rows through four shared
    per-node buffers (exchange / ws_message / ws_session / test_execution), so
    queue depth is installation-scoped: it lives in `system_metric_snapshots`
    (no tenant column) and the Metrics tab's "Recording Queue" timeline is the
    whole proxy's backlog no matter which tenant is selected (chip added
    2026-08-29 to make that visible).
  - Questions to answer: does one noisy tenant's backlog delay every tenant's
    recording (head-of-line blocking through the shared buffer + writer)? Would
    per-tenant buffers give fairer backpressure (recording blocks at watermarks,
    never drops — so today the whole node blocks together)? What would depth
    metrics/graphs look like per tenant, and what's the cost (buffer + writer +
    gauge per tenant per buffer type)?
- [ ] Should we "copy" claude codes command-k: Press "Tab" for actions?
- [x] Generated test ids defeat the staleness relevance gate (split out of the
  completed "Unify the four create-from-exchange surfaces" item, 2026-08-29)
  - DONE 2026-09-06 (uncommitted), bounded to `RequestIdentity.evaluate/3`.
    Generated vs adopted is read off `source_exchange_snapshot["request_headers"]`
    (the exchange's own headers, verbatim — the test's `request_headers` are
    not evidence, creation writes the minted id into them). For a generated id
    the `REACTIVE-PROXY-TEST-ID equals <id>` condition is split out of the
    conditions gate and satisfied by a request carrying NO test id; a request
    carrying a different id is still evaluated against it by the serving-time
    rules and fails. Adopted ids, non-equality operators and tests without a
    snapshot are enforced as written. The pairing explanation lists only the
    conditions actually paired on (`["method", "url"]`), so the UI needed no
    change. Tests: `request_identity_test.exs` ("generated test ids") and an
    end-to-end block in `similarity_matcher_relevance_test.exs`. Doc:
    `docs/TEST_STALENESS.md` relevance-gate section.
  - `RequestIdentity.evaluate/3` runs `ConditionEvaluator.conditions_match?` first,
    so a mock or spy whose id was GENERATED (the request sent none) can never be
    `:adoptable` — always `{:drift, :conditions}`. The `source_exchange_snapshot`
    the UI/MCP surfaces now write is necessary but not sufficient for those tests.
    Long-standing for mocks, now true for spies too. Adopted-id tests are fine (the
    client keeps sending the header), which is why auto-mock staleness works.
- [ ] Validate switching a certificate on a live system — swap the active cert (tenant MITM CA, reverse-proxy server certificate, secure-ingress endpoint cert, upstream client identity) on a running server and confirm new connections pick it up without a restart: cache/ETS refresh actually fires, on-disk cert/key files are rewritten, in-flight connections keep the old cert cleanly, and no handshake failures appear during the swap window.
- [ ] Manually test body transformers
- [ ] Add Role/Flag: Allow user to see masked data. Should also control what API/MCP users can see
  - Surveyed 2026-08-29. Masking today is **display-only and web-only**, and the
    two web surfaces apply *different halves* of `DataMasker`:
    - Exchange / search / replay views → `config_masked_key?/3`: the tenant's
      configured list only, built-in patterns deliberately NOT applied
      (documented at `http_exchange_components.ex:1461`).
    - Test editor → `sensitive_key?/2`: built-in patterns, plus the tenant's
      list as of 2026-08-29 (it passed no `tenant_id` before, so the configured
      list was silently ignored — fixed, `tests_editor_masking_test.exs`).
    The editor renders a password input with a reveal toggle rather than
    substituting `mask_value()`, which is correct there: you must be able to
    edit the value, and saving `**********` would write the mask into the test.
    Any role/flag has to decide which of these two rules it gates, or unify them
    first.
  - ⚠️ **MCP and JSON:API return everything unmasked.** No `DataMasker` under
    `lib/reactive_proxy/mcp/` except `proxy_tools.ex`, and none in the
    controllers — so an API/MCP caller reads exchange and test headers, query
    params and bodies in the clear on surfaces where the web UI would mask them.
    That is the real gap this item names, and it is larger than the UI role: a
    reader token today sees strictly more than a logged-in user does.
  - Scope note: masking never affects storage. What is stored is `DataRedactor`'s
    call, made once before the exchange row is written — see the
    create-from-exchange item above for why the testing code holds no policy of
    its own. One EMISSION policy now exists alongside them: the tenant setting
    `strip_mock_response_headers` (default `["set-cookie"]`, backfilled to
    existing tenants by `20260829122355`) names response headers never copied
    into a mock created from an exchange. Applied AT CREATION (mocks only —
    a spy never serves its stored response headers; they are the reference
    `ResponseDiffer.diff_headers/2` compares live traffic against), so the
    stored mock is what it sends and existing mocks are unaffected. Lives in the
    Tenant resource's `@testing_fields`, so it surfaces on the Testing &
    Auto-Mock settings tab and the JSON:API `/:id/testing` route — NOT on MCP
    and NOT in export/import, because no testing setting is. That is the gap
    the two "Export/import does not cover all tenant settings" and "MCP
    settings tools do not cover all tenant settings groups" items track.
    ⚠️ `ResponseDiffer.@volatile_headers` already ignores `set-cookie`, so the
    default costs nothing in drift terms — but a tenant adding a NON-volatile
    header to the strip list gets a permanent phantom "removed" diff on every
    stripped mock.
  - `sensitive_key?/2`'s built-in patterns are **substring** matches ("auth"
    matches `X-Author`, "token" matches `X-Custom-Token`). Fine for choosing a
    password field; do not reuse them for anything destructive or for an
    authorization decision without tightening them first.
### Components & Code Quality
- [ ] Clean up README 
- [ ] Verify installation steps in README

### User Management & Admin
- [ ] Manually test the invite flow end-to-end (add member, receive email, set password, login)
- [ ] Can we make the send email part of users a configurable option?

## Proxy/Backend

### Features
- [x] Support compressed mock responses. Today a mock built from an exchange
  whose body the recorder decompressed serves plaintext, and creation drops the
  recorded `content-encoding` (`TestFromExchange.response_headers/3`) so
  clients don't try to gunzip it — correct, but the replay is no longer
  wire-faithful: a client that only accepts (or asserts on) compressed
  responses sees different framing than the origin sent. Options: (a)
  re-compress at serve time when the stored mock carries a
  `content-encoding` the operator set (respecting the request's
  `Accept-Encoding`), or (b) keep the original compressed bytes alongside the
  decompressed body at record time and let the mock serve those with the
  header intact. Note the inverse already works: with decompression disabled
  the stored body is the raw compressed bytes and the header survives
  creation, so the mock replays compressed today — this item is about tenants
  that keep decompression ON (the default) and still want faithful replays.
  - DONE 2026-09-06 (uncommitted): option (a), re-compress at serve time. New
    nullable `tests.response_content_encoding` (migration
    `20260906063344`, applied to the TEST db only — the USER migrates dev),
    prefilled by `TestFromExchange.response_content_encoding/2` on every
    create-from-exchange surface and in auto-mock create/update, editable in
    the editor ("Serve compressed as"), carried by JSON:API, MCP
    create/update/get_test, YAML export (`response.content_encoding`) and the
    compiled-mock bake. `TestExecutor.maybe_recompress/3` compresses only
    when the request's Accept-Encoding accepts the coding
    (`Compression.accepted?/2`, RFC 9110 §12.5.3); a different-coding-only
    client, a missing header or a compress failure serve identity. Option (b)
    rejected: every consumer of a mock body (editor, diff, staleness,
    export, assertions) works on plaintext, so a second compressed copy goes
    stale on the first edit. Plus opt-in `negotiate` (never prefilled):
    `Compression.negotiate/2` picks the client's highest-q coding among
    gzip/br/zstd/deflate, ties to gzip for CPU. Doc:
    `docs/MOCK_COMPRESSED_RESPONSES.md`.
- [ ] External notification delivery (email/webhook/Slack alerts on cert expiry, rate-limit trips, cleanup failures) + user-configurable notification preferences/thresholds. Gate via Licensing (new licensed feature flag).
- [ ] Record exchange disposition for client-abandoned/aborted exchanges. `status_code` stays whatever upstream actually said (nullable — null if the head never arrived), plus new fields: `disposition` (`:delivered` | `:client_aborted` | `:upstream_aborted` | `:proxy_error`), `abort_phase` (`:request_body` | `:awaiting_response_head` | `:response_body`, nil when delivered), and delivered-bytes vs advertised (content-length). It's the only shape that would have let us read `019e9cf4-f069` (page-11 attempt 1, 2026-06-06) at a glance: "200, 7.9 MB advertised, 0 delivered, client aborted while awaiting head." Today that row records as a plain 200 with 0 bytes — indistinguishable from a real empty 200. Bonus: lets latency percentiles/UI exclude aborted exchanges (its 41 s "response time" was time-until-a-head-nobody-waited-for). Prior art: HAProxy termination flags / Envoy response flags (not nginx-style fake 499 in `status_code`, which destroys the real upstream status).
- [x] Export/import does not cover all tenant settings — four whole groups are silently dropped
  - Surveyed 2026-08-29. `ExportImport.Exporter` writes nine settings sections
    (`recording`, `protocol`, `ssl`, `rate_limits`, `pool`, `masking`,
    `retention`, `storage`, `connection_quota`). Missing against the Tenant
    resource's field groups:
    - **redaction** — `redaction_enabled`, `redact_headers`,
      `redact_query_params`, `redact_body_patterns`. ⚠️ The sharpest one: these
      live in the resource's `@masking_fields`, so an operator who exports a
      tenant, sees a `"masking"` block and imports it elsewhere gets the mask
      lists and **none of the redaction rules** — the destination silently
      stores in the clear what the source destroyed before storage.
    - **testing** — the whole `@testing_fields` group:
      `default_test_organize_by`, `auto_mock_{create,update,delete}_enabled`,
      `ignored_diff_patterns`, `assertion_ignored_field_patterns`, the five
      `staleness_*` settings, and `strip_mock_response_headers`.
    - **monitor** — `monitor_max_scan_rows`.
    - **reverse_proxy** — the whole `@reverse_proxy_fields` group.
  - The importer feeds each exported block straight into the matching Ash
    action (`try_update_settings(tenant, :update_masking, settings["masking"], …)`),
    so a section can only carry fields its action accepts. Adding
    `"redaction"`, `"testing"`, `"monitor"` and `"reverse_proxy"` blocks means
    pairing each with `:update_masking`/`:update_testing`/… accordingly.
  - Cheap guard worth adding with the fix: a test that walks the Tenant
    resource's field-group attributes and fails on any field no export section
    carries, so the next added setting cannot be forgotten.
  - DONE 2026-09-05 (uncommitted). `Tenant.settings_field_groups/0` is now the
    single source of truth (`{group, action, fields}` triples) and
    `Tenant.settings_fields/0` the union. The export carries EVERY settings
    field except the identity pair `name`/`disabled`: new blocks `redaction`
    (own block, fed to `:update_masking` merged with `masking`), `testing`,
    `monitor` (new dedicated `:update_monitor` action + JSON:API
    `PATCH /tenants/:id/monitor`) and `reverse_proxy`, plus the fields the
    existing blocks had quietly skipped (protocol allow-lists, retry policy,
    body_inspect cap, bridge tri-states, `rate_limit_persist_*`, H2 retry
    knobs, `inbound_http2_max_concurrent_streams`, `streaming_h1_pool_size`,
    and BOTH storage-tuning fields — `body_max_size_bytes` /
    `websocket_max_body_size_bytes` had never been exported). Found en route:
    the `ssl` block was exported but never imported (now merged into the
    protocol update). Format version stays 1 — blocks are additive and a
    missing block is "no statement", so old exports import unchanged (pinned
    by a test). Guards: `test/reactive_proxy/export_import/
    settings_coverage_test.exs` (every field in exactly one section, no
    unknown keys, no duplicates) and `settings_round_trip_test.exs` (every
    field non-default on a source tenant → export → import → equal on the
    destination; the fixture itself is checked against the field list).
- [x] MCP settings tools do not cover all tenant settings groups
  - Surveyed 2026-08-29. `Mcp.SettingsTools` exposes ten update actions
    (`basic`, `masking`, `recording`, `protocol`, `retention`, `rate_limits`,
    `pool`, `storage`, `connection_quota`, `reverse_proxy`). Missing:
    **`update_tenant_testing`** (the whole `@testing_fields` group, including
    `strip_mock_response_headers`, the auto-mock toggles and the staleness
    knobs) and **monitor** (`monitor_max_scan_rows`).
  - The convention to follow: the tool module mirrors the resource's
    `@*_fields` module attributes as its own lists, declares one `argument` per
    field, and calls the matching Ash update action — so a new group is a field
    list plus an action, not new logic.
  - Same guard idea as the export item: assert every field group has an MCP
    action, so the two cannot drift.
  - DONE 2026-09-05 (uncommitted). `Mcp.SettingsTools` no longer hand-copies
    field lists — `get_tenant_settings` and the rate-limit gate read
    `Tenant.settings_field_groups/0`. New `update_tenant_testing` (staleness
    knobs stripped when `advanced_staleness` is off, mirroring the retention
    gate) and `update_tenant_monitor`; `update_tenant_protocol` gained the four
    streaming/bridge fields and `update_tenant_pool` the two it lacked. Found
    en route: `update_tenant_reverse_proxy` was registered in the MCP domain
    but missing from the router's `tools:` allowlist, so no client ever saw it
    — added. Guard: `settings_coverage_test.exs` asserts every group has an
    `update_tenant_<group>` action whose arguments equal the group's fields,
    and that every settings tool is both registered in `ReactiveProxy.Mcp`
    and allowed through the router. Tool tests in
    `test/reactive_proxy/mcp/settings_tools_test.exs`.
### Database

## Code Quality & Refactoring
- [ ] Can we start fresh with one migration? (The UUIDv7/rename batch it was going to umbrella is all DONE as of 2026-09-05, so this stands on its own now.)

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
- [ ] Implement HTTP/2 CONNECT method support (RFC 7540 Section 8.3)
  - STALE (verified 2026-08-05): the claimed in-progress branch `feature/http2-connect` no longer exists locally or on the remote, and `docs/HTTP2_CONNECT_IMPLEMENTATION_PLAN.md` is gone too. If still wanted, re-scope from scratch against the streaming codecs (H2HolderCodec), not the legacy handler the old plan targeted.
- [ ] Add support for "sampling" during high load - e.g. only record 1 in N requests when load is high

- [ ] When scaling to more pools we should create new pools asynchronously so that we don't block the main process, -- Not sure about this
- [ ] Add auto shrink/grow of pool based on max number of "ports" per tenant. 
- [ ] Add per host(per tenant) pool settings
- [ ] Should we listen to multiple ports that only allow http, https or https/2?
  - 8888 All protocols
  - 8887 https only
  - 8886 http only
  - 8885 https/2 only
- [ ] Add "Simulator" feature to /tests. The idea is to have a way to simulate traffic based on recorded exchanges. So you can replay traffic to a target system based on recorded exchanges. Or maybe we have to use use Probes
- [ ] Should we combine the search and monitor page?
- [ ] Add an admin dashboard with stats and graphs
- [ ] Remove app level certificate and use per tenant certificates only
- [ ] Create rule form exchange, similar to create test from exchange
- [ ] Investigate: RFC 8441 "Bootstrapping WebSockets with HTTP/2"
- [ ] **Size-based data cleanup**: Implement `enforce_storage_limits` in DataCleanupWorker to delete oldest records when tenant exceeds `max_http_exchanges_storage_mb` or `max_websocket_messages_storage_mb` limits (FIFO deletion)
- [ ] Support for large file uploads/downloads in Probes and Tests (streaming, multipart/form-data)
- [ ] Should we support http/2 for our outbound connections in Probes and Tests?

# Completed Items

## General

- [x] Add "Download large files from Maven" to observatory
  - Fourth Observatory run type (`download`, feature 037): Maven resolves the
    JRuby tree direct and through the proxy in a docker sidecar, every artifact
    is SHA-256 compared, and the run is triggerable from the Downloads tab, MCP
    (`run_download_test`) and a cron schedule. Basic auth minted on the Load
    Test tenant; see `docs/OBSERVATORY_COMPILED_MODE.md`.
- [x] Do we have FK for connection table and exchange tables, if so can we have different retention times
  - Reviewed 2026-08-22: NO FKs on any traffic table (the UUIDv7 repartition `20260321171500` recreated them without references; `http_exchanges.*_connection_id` were always bare uuids). Per-table retention ALREADY exists: `inbound_connections_retention` / `outbound_connections_retention` on Tenant, used by `PartitionCleanupWorker` (gated by `:advanced_retention`; free tier uses `http_exchanges_retention` for everything). Diverging is safe — links are soft ("show connection" is a filter → empty list), and FKs would block `DROP TABLE` partition retention anyway.
- [x] Add support for partition by day and by month
  - [-] Test day partitioning
  - [-] Test month partitioning
- [x] When navigation to a "modal", for example show Test Execution, then the return to takes us to the correct view, but the expanded rows are no longer expanded. And in /search the result list is empty
- [x] Change to username instead of email login
  - Narrowed 2026-08-05: Free mode is already username-only ("admin", PR #71); remaining scope is licensed/multi-user mode, which still uses email login
- [x] Cant delete tenants
  - Done 2026-08-22: deletion is hard but possible and identical across UI, MCP and the new `DELETE /api/json/tenants/:id`. Rules live in the Tenant `:destroy` action (`TenantDeletable` validation + `CascadeTenantDeletion`): tenant must be disabled, have no OTHER members (the acting super admin's own membership no longer blocks — that was the dead end), and the operator must first delete environments, variables, tests, rules, scenarios, saved searches, auth profiles, API keys (incl. keys defaulting to the tenant), all certificate kinds and reverse sites; the error lists each kind with a count. Proxy users, recorded traffic (partitions dropped post-commit + global-default rows purged), version rows, files and caches go with the tenant. See `docs/TENANT_DELETION.md`.

- [x] Advanced search on Test Result =true|false does not work
- [x] "Ignored Assertion Body Fields (JSON Paths)" does not work
  - DONE 2026-08-25 — the paths never reached a MOCK's request
    assertions: those are evaluated by `TestExecutor.evaluate_request_assertions/3`,
    not `Assertions.Evaluator`, which is what folds `:global_ignore_fields` in
    (spies and probes always got them). Applied at evaluation now, and baked
    into compiled modules at compile time — compiled mocks baked no assertions
    at all before, so they evaluated none.
- [x] "Ignored Assertion Body Fields (JSON Paths)" is not visible in view mode
  - DONE 2026-08-25 — view-mode row added to Testing & Auto-Mock,
    next to the other ignore lists.
- [x] Search page should first list the 20 hits in the table then go on with the stats/graphs. And lets add a excution/search time info
- [x] Rename SEQ in test/policy to STEP
  - No, would conflict with STEP in test scenarios
- [x] Change the order of Response Assertions and Request Assertion in Spies UI

## UI/Frontend
- [x] Add pagination to Tables in Admin, i.e Proxy Users, Tenant Members, API Keys
  - Also unify the UI in admin
  - DONE 2026-09-05. Tenant Members and API Keys already paginated; the real gaps
    were Proxy Users, the four cert/site tabs, Authorization Profiles and both
    notification feeds. Now: one helper
    (`ReactiveProxyWeb.Live.Shared.Pagination` — `assign_page/5` slices and writes
    the four assigns `reactive_pagination` reads, `parse_page/1` re-exports
    `SafeParams.to_page/1`, `offset/2` + `total_pages/2` for the two tables that
    page in the DB), replacing seven copy-pasted `paginate_*` helpers. One page
    size (10) for tenant tables; Admin Users/Tenants keep 20 and keep DB paging —
    they are the only unbounded ones. One event shape (`page_event=` +
    `phx-value-page`); the three-event `prev/next/goto` pattern is gone from admin.
    Every `:if={@x_total_count > 10}` guard deleted — the component already hides
    itself at one page, and the guard hardcoded the page size.
  - Table markup unified: Proxy Users (a card list) and the four cert/site tabs
    (hand-rolled flex tables duplicating `reactive_simple_table`'s header CSS)
    all render through `reactive_simple_table` now; their streams became plain
    lists, since none used `stream_insert`/`stream_delete` and pagination needs a
    list. `reactive_badge` gained `attr :rest, :global` (it could not carry an
    `id` or `title`, which is *why* tabs hand-rolled badge spans) plus indigo /
    amber / orange / cyan; `reactive_pagination` gained an optional `id` for pages
    that render more than one control.
  - Also fixed en route: `goto_page` never clamped, so a stale page number after a
    delete rendered an empty admin table — the clamp now lives in `load_users/1` /
    `load_tenants/1`, the only place that knows the row count, so it covers every
    path. Authorization Profiles' `find_profile/2` and token-status map now read
    the full list, not the visible page, or every row on page 2+ would have been
    "not found" by its own action buttons.
  - NOT done (deliberate scope): `tests_live`, `observatory_live`,
    `scenarios_tab`, `executions_tab`, `tests_list_tab`, `metrics_tab` and
    `routing_rules_live/index` still hand-roll `ceil(total_count / per_page)` —
    they are other pages, not admin tables, and several page in the database
    against traffic tables. They are the obvious next users of the helper.
  - Untested surfaces found: `certificates_tab` (tenant CA + domain certs) and
    `ssl_verification_tab` (upstream CAs) have no test file at all — their
    pagination refactor is covered only by the helper's unit tests.
  - Width fixes found by looking at the running app (none of these are covered by
    tests — they are layout, and the suite cannot see them):
    - ⚠️ The conversion to `reactive_simple_table` DROPPED the `min-w-[Nrem]`
      wrappers the four hand-rolled tables had, and the shared component had no
      floor of its own (`w-full min-w-0`). Below ~1024px the `flex-1 min-w-0`
      column shrank toward zero and its `break-all` content stacked ONE CHARACTER
      PER LINE. `reactive_simple_table` now takes a `min_width` attr (default nil)
      and the four tabs pass back their original floors (64/64/56/52rem).
      Any new table with a flexible column holding unbreakable content — a cert
      subject, a fingerprint, a URL — needs one.
    - Proxy Users was hiding its Authentication and Usage columns below `lg`/`xl`
      while the Access Certificates table on the SAME page scrolled instead. Two
      responsive strategies on one page is the drift this task existed to remove,
      and hiding Authentication is worst on the tab that is about authentication.
      Both now scroll.
    - The Variables tab's environment selector was a tab strip
      (`nav[aria-label="Environments"]`) with `whitespace-nowrap` tabs,
      `space-x-8` and NO overflow container, so with SIX environments it was
      1182px inside an 889px box and pushed the WHOLE PAGE sideways. It is now a
      dropdown (operator's call) — one control regardless of how
      many environments exist, and it shares the row with Add Variable. It uses
      the app's TOOLBAR select style (compact `text-xs px-2 py-1 rounded` inside a
      `phx-change` form with an `aria-label`, as on the Metrics tab), NOT
      `reactive_select`/`reactive_filter_select` — those are the form-field and
      filter-panel styles (`h-[38px] px-3 py-2 text-sm` with a block label above),
      which is a different control for a different job. The
      `select_env_tab` handler is unchanged: the select is wrapped in a
      `phx-change` form whose field is named `id`, so it still arrives as
      `%{"id" => env_id}`.
    - The Environments card list was the last unpaginated stream on the tenant
      page. Paginated — but `environments_list` stays the FULL list, because the
      selector strip below must offer every environment, not just the visible
      page. There is a test pinning exactly that.
- [x] Zooming in the Metrics graphs does not work
- [x] The create mock/spies from Exchanges now open the test editor instead of
  creating on the click
  - The row menu navigates to `/tests/new?type=...&from_exchange=...&return_to=...`.
    `TestsLive` seeds the editor with `TestFromExchange.params/4` — the same
    builder the JSON:API action and the MCP tool use — so the operator lands on
    exactly the test those would have written, sees every field, and nothing
    exists until they press Save.
  - A small confirmation modal was built first and rejected: half a form is
    worse than either end of the choice. The full editor already existed, so
    routing to it duplicates no UI.
  - **Four pre-existing bugs had to be fixed to make that route work**, all of
    them on the editor and none previously covered by a test:
    1. Saving a brand-new test crashed the LiveView with a `KeyError` before it
       reached the database, for every type. `build_new_test/1` omitted
       `request_headers`, `query_params` and `labels`, which the save handler
       reads straight off the map. `/tests/new` had simply never worked.
    2. The save filtered params through an allow-list that named none of
       `target_url`, `target_method`, `timeout_ms` or `environment_id`, so a
       probe could not be created at all (the resource refuses one with no
       target) and an environment could never be set.
    3. Unchecking "Enabled" did nothing: the checkbox had no hidden companion,
       so an unchecked box posted nothing and the save defaulted it back to true.
    4. A spy's response headers were filtered as if it were a mock. A spy's
       stored headers are the reference `ResponseDiffer` compares live traffic
       against, so dropping `content-length` from the reference and not from the
       samples reported permanent phantom drift.
- [x] In Tests add "Staless check button" to the rows. And add support for stalness enable/disable and delete on the node level
  - Verified 2026-08-22: all three exist in `tests_list_tab`. Row-level check is the `check_staleness` button (`tests_list_tab.html.heex:589`, handler `:1600`); node level has `node_check_staleness` (`:1650`) plus `node_enable_tests` / `node_disable_tests` / `node_delete_tests` (`:1757`–`:1765`). The staleness buttons are gated on `Licensing.feature_enabled?(:test_staleness)`.
- [x] Improve the diff and UI for test staleness. And make this an optional feature
- [x] In the instructions regarding install cert, make the examples use the current active cert.
- [x] Move "Server Certificates" to "Reverse Sites" (In tenant admin)
  - Done 2026-08-13: the tab is gone; `ServerCertificatesTab` renders as a section below the site list in the Reverse Sites tab. `?tenants_tab=server_certificates` is NOT aliased (falls through to "Unknown tab") — deliberate.
- [x] Should we remember where we where in admin(e.i show the customer tenant) when we navigate between tabs?
  - Done 2026-08-13: yes, for tenant AND user detail pages. `Live.Shared.AdminReturn` stamps `admin_tenant`/`admin_user` into the query the navbar already carries between pages, so "Admin" returns to the page you were on. Cleared on landing at `/admin`, by "← Back to Admin", and by the not-found redirects. Deliberately NOT stored on `current_user.current_tenant_id` — that attribute is load-bearing for tenant scoping.
- [x] In expanded Exchange: The sub collapsible sections like: Summary, Transport. Their links needs have a tooltip/data for command-k so they say: Collapse Summary/Expand Summary
- [x] Collapsing a expanded view does not work all the time, and we should a progress indicator

## Features
- [x] H2→H1 bridge request-body throughput floor (slow-drip / R.U.D.Y. hardening)
  - DONE 2026-09-05: Apache MinRate-style floor via one pure module
    (`Streaming.BodyRateFloor` — progress EXTENDS the deadline by bytes/rate,
    clamped to one idle window; time blocked on the upstream is excluded) used by
    ALL inbound body loops: the translator, both H1→H1 pumps, the H1→H2 drain and
    the prebuffer. Per-tenant `inbound_body_min_rate_bytes_per_sec` (pool
    settings; default 500 B/s; 0 disables). Refusal = 408 at every door (H2:
    synthesized 408 + RST(NO_ERROR), RFC 9113 §8.1); reasons
    `:inbound_body_too_slow` vs `:inbound_body_timeout` — the idle body timeout is
    a 408 too now (it fell through to 502 on the H1 door before). Found en
    route: the content-length reads used `recv(n)` and so waited for a whole
    64 KiB block per read_timeout — a large upload slower than ~2 KiB/s already
    502'd; now `recv(0)` + the existing buffer-split clauses.
  - Context: `H2ToH1Translator.loop_request_body` now uses an idle-since-last-progress deadline (top-of-loop `remaining <= 0` check; empty-DATA no-op frames no longer advance it), closing the zero-effort empty-frame drip. This bounds the IDLE gap between progress, NOT total upload time.
  - Remaining gap: a client dripping 1 real byte just under each idle window can still hold an H1 holder stream open indefinitely. This matches nginx's baseline (`client_body_timeout` is idle-only); the recognized defense is a minimum data rate — Apache `mod_reqtimeout` `body=…,MinRate=N` (typ. ~500 B/s).
  - Decision needed (deferred): throughput floor (min bytes/sec over a window) vs. a generous absolute duration cap. Prefer the floor — Envoy leaves its total `request_timeout` OFF by default precisely because a hard cap breaks legitimate streaming/large uploads. Needs a tunable (e.g. per-tenant min-rate) + a chosen value.
  - Also mirror the fix into the H1→H1 path (`H1PoolForwarder.prebuffer_request_body`), which has a milder version of the same exposure (bounded there by Content-Length / the inspection-buffer cap).
## UI/Frontend
- [x] We should improve the notification system to include critical events such as: 
   - Our error logging for "CRITICAL: 3192 ports open (threshold: 1000)
   - Have the system call its own health check and report errors
- [x] `CertificateExpiryChecker` does not cover reverse-proxy server certificates — DONE 2026-08-22 (uncommitted): `find_expiring_server_certs/3` (filters `not_after`, no active flag — every stored cert is reported, same stance as upstream CA certs; skipped when `:reverse_proxy` is unlicensed), `format_cert_type(:server_cert)` = "Server certificate", `cert_link/2` → `?tenants_tab=reverse_sites`; moduledoc type list corrected. Tests: "reverse-proxy server certificates (feature 026)" describe in `test/unit/workers/certificate_expiry_checker_test.exs`; doc paragraph in `docs/REVERSE_PROXY.md` §3a.
- [x] (Follow-up audit to the `a76117b1` dead-flow-control cleanup) legacy-pool-monitor machinery in `http_proxy_server.ex`
  - Verified 2026-08-22: gone. `pool_pid`, `:http2_pool_pid`, `:http2_pool_monitor_ref` and the `{:DOWN, ...}` pool-monitor handling no longer appear anywhere in `lib/` — they went with the legacy forwarding removal (`http_proxy_server.ex` is now ~2,950 LOC; `streaming_http_adapter.ex` and `websocket_handler.ex` are deleted, and `Mint.WebSocket` is gone with them).
- [x] (PR #63 review, low-sev) `streaming_http_adapter.ex:~237` bare-`spawn` H2 response drainer — MOOT 2026-08-22: the file no longer exists (deleted with the legacy forwarding path), and nothing in `lib/`, `test/` references `StreamingHttpAdapter`.
- [x] (PR #63 review, low-sev) `h2_to_h1_translator.ex` synchronous `:ready` handshake — FIXED (verified 2026-08-22). The module moved to `proxy/streaming/bridge/h2_to_h1_translator.ex`; `do_start/5` now returns the handle straight off `spawn_link` and the `receive … after 1_000` is gone, with the reasoning recorded in-file at `:112-120` (the owner's `feed_body`/`abort` simply queue in the child mailbox).

- [x] Decide the fate of the rule evaluation-mode cache TTL (`@eval_mode_cache_ttl_ms`, `RoutingRules.RuleEvaluator`)
  - DONE 2026-08-23 (uncommitted) — **option (b)**, stale-while-revalidate. The
    deployment shape is multi-instance (`deploy/ha-example`), so dropping the TTL
    was out; the fix was to stop a request ever paying for it.
  - `@eval_mode_cache_ttl_ms` is now `@eval_mode_ttl_ms` and is a *revalidation
    trigger*, not a request-path cost: an expired entry is served as-is and the
    compilation-status read runs in a `Task` under `ReactiveProxy.TaskSupervisor`.
    So after the first request for a tenant, that DB read never lands on a
    request again — the recurring ms spike in the monitor's Rules badge is gone —
    while the expiry still bounds how long a second instance can miss a peer's
    activation.
  - Guards, all with tests: single-flight via an `:eval_mode_refreshing` ETS slot
    (`insert_new`), stealable after `@eval_mode_refresh_lock_ms` (30s) so a
    killed task can't wedge a tenant; `@eval_mode_max_stale_ms` (15 min) ceiling
    past which the caller does pay, so persistent refresh failure degrades to the
    old behavior rather than serving an answer nobody confirmed;
    `commit_refresh/4` writes only if the entry it set out to replace is still
    there, so a refresh in flight during an activation cannot resurrect the
    pre-activation mode and pin it for another TTL.
  - ⚠️ **Latent bug fixed en route:** `fetch_evaluation_mode/1` collapsed
    `{:error, _}` into `:interpreted` **and cached it**, so one DB blip dropped a
    tenant off its compiled rules for a full 5 minutes, silently. It now returns
    `{:ok, mode} | :error`; only `{:ok, _}` is cached, and the error is logged.
  - Review fixes (2026-08-23, same day): a 5s **negative-cache window**
    (`@eval_mode_error_retry_ms`, key `:eval_mode_retry_after`) so a failing DB
    costs one read per window per tenant, not one per request, and never spawns
    a refresh Task per request; a failed sync read past the staleness ceiling
    now serves the STALE mode, not `:interpreted`; `resolve_compiled_mode/2`
    returns `{:ok, _} | :error` and only `:not_found`/`:code.load_binary`
    failures are cacheable (a DB error reading bytecode is not — it used to be
    cached as interpreted, pre-existing); every confirmed-mode write goes
    through `store_mode/4`, which drops the TTL-less `:host_has_rules` verdicts
    when the mode actually changed; a failed rules read no longer caches a
    `false` host gate; `start_child` is wrapped in `catch :exit`. Telemetry
    `[:reactive_proxy, :routing_rules, :eval_mode, :refresh_scheduled |
    :refreshed | :refresh_failed]`, registered in `RoutingRulesHandler`. Tests:
    `test/reactive_proxy/routing_rules/rule_evaluator_eval_mode_cache_test.exs`
    (the CAS test is deterministic: it holds the shared sandbox connection in a
    transaction so the refresh task's read queues behind the re-prime).
  - Still open (unchanged, and now a genuine safety net rather than the only
    mechanism): cross-instance invalidation via PubSub once clustering is on.
- [x] Add cheap load-balancer liveness probe (`/up`)
  - Done 2026-08-22: `ReactiveProxyWeb.UpController` — unauthenticated, no DB, no session, no pipeline. 200 when the proxy listener is up with running accept workers; 503 when it is gone, has zero workers, or `ProxyHelpers.shutting_down?/0` is set. Body: `draining`, `proxy.{port,acceptWorkers,activeConnections}`; `cache-control: no-store`. Deliberately NO node identity — unauthenticated endpoint, and `node()` leaks the internal host/IP.
  - ⚠️ Correction (review, 2026-08-23): the SIGTERM 503 window does NOT exist. `:shutting_down` is set by `HttpProxyServer.terminate/2`, but `Application` lists `Proxy.Supervisor` BEFORE `ReactiveProxyWeb.Endpoint` and OTP terminates children in reverse — Phoenix stops serving first, so an LB polling through a SIGTERM sees refused connections, never `draining: true`. It still evicts the node, just less gracefully. The `draining` branch goes live only for a flag set while the endpoint is up, which is the follow-up below.
  - ⚠️ The load-bearing detail: `config/prod.exs` excludes `/up` from `force_ssl`. Without it a plain-HTTP probe gets a 301 before reaching the controller, and any LB check accepting 3xx (like the old `rstatus ^[23]`) would call a draining node healthy forever. Both `deploy/ha-example` HAProxy configs now check `GET /up` with `http-check expect status 200`.
  - DB health is deliberately NOT part of the verdict — failing readiness on a shared dependency would pull every node at once. That stays in the deep bearer-gated `/health`.
  - Follow-up DONE 2026-08-23 (uncommitted): **preemptive drain**, round-one item 2 in `docs/MULTI_INSTANCE_DEPLOYMENT_PLAN.md`. `HttpProxyServer.start_draining/0` / `stop_draining/0` / `draining?/0` (delegating to `ProxyHelpers`) flip a `{HttpProxyServer, :draining}` persistent_term that takes `/up` to 503 while the node **keeps accepting and serving unchanged** — deliberately a SEPARATE flag from `:shutting_down`, which the H1/HTTPS/CONNECT keep-alive loops read to bail before their next request (right for a closing listener, wrong for a drain). `/up` reads both flags and reports `reason: "draining"` vs `"shutting down"`; `reset_draining_on_boot/0` clears the flag at `Application.start/2` (persistent_term outlives an in-VM app restart); the hold is clamped at 120s (a hold longer than the orchestrator grace period is SIGKILLed before the drain runs).
  - **The SIGTERM 503 window now exists**, closing the correction above: `Application.prep_stop/1` sets the drain flag while the whole tree is still up, then holds for `REACTIVE_PROXY_SHUTDOWN_DRAIN_HOLD_SECONDS` (`Defaults.shutdown_drain_hold_seconds/0`) so the LB can poll and act. Default **0** — a hold is only useful behind an LB, and paying it on every `mix phx.server` restart and at the end of every test run would be a tax for nothing. Keep the orchestrator's stop grace period above hold + `REACTIVE_PROXY_SHUTDOWN_DRAIN_SECONDS` + 5s. `prep_stop/1` never raises; a crash there would abort the orderly stop.
  - ⚠️ Behavior change: `/up` now checks the drain flags BEFORE the `DISABLE_PROXY_SERVER` branch, so a drained **web-only** node also reports 503 (it is still behind the LB, and `prep_stop/1` drains every node). `/up` distinguishes `reason: "draining"` from `reason: "shutting down"`; `/health` reports a drained node as `UP` with `draining: true` rather than DOWN — the listener is healthy, an operator took it out of rotation on purpose, and calling that an error would page someone mid-deploy.
  - Not built (deliberate): an authenticated HTTP endpoint for the same lever. RPC is this project's documented ops path and needs no new auth surface on an action that takes a node out of production. Tests: `test/reactive_proxy/proxy/preemptive_drain_test.exs`.
- [x] When creating a Spies from an exchange we should suggest a REACTIVE-PROXY-TEST-ID, just like we do for mock
- [x] When creating a Mock/Spy from Exchange we should detect if the request sends a REACTIVE-PROXY-TEST-ID header and use that. And the detection must be case-insentive
- [x] Unify the four create-from-exchange surfaces
  - DONE 2026-08-28/29 (uncommitted) — the monitor HTTP tab, Search, the
    `Test.create_from_exchange` action (JSON:API) and the MCP
    `create_test_from_exchange` tool (which does NOT route through that action)
    all build through `Testing.TestFromExchange.params/4`; each keeps only its own
    fetch/authorize/notify. Test-id rules live in `Testing.TestIdHeader`. Net −390
    lines. Parity pinned by `test/live/create_from_exchange_parity_test.exs`: one
    exchange through all four surfaces must produce identical tests.
  - Defects it fixed: **"Create Probe" from Search created nothing** (no
    `target_url`, which the resource requires — every click failed validation);
    **no `source_exchange_snapshot` from the UI or MCP** (only the Ash action wrote
    it); **no metadata capping outside the Ash action** (long `user_agent` /
    content type = 22001 on the varchar(255) columns); **two contradictory test-id
    conditions** in the monitor when the request already carried the header.
  - Behavior settled where the four disagreed: probes get NO conditions
    (`TestMatcher` rejects probes — dead data) but DO get the recorded status code
    as an assertion; name is `"<METHOD> <url>"` everywhere (Search dropped its type
    prefix); description is `"Created from exchange <id>"`; response headers are one
    flat filtered map (the monitor wrote the legacy structured shape).
  - Conditions = method + URL + test id + identifying `reactive-proxy-*` headers.
    Creation instructions (CREATE/UPDATE/DELETE/SPY-URL/MOCK-URL/SPY-SEQ/LABELS/
    COUNT-EXCLUDE-PATH/DELAY/ASSERT-REQUEST-BODY*) are excluded — the monitor used
    to condition on them, so a mock built from a `TEST-CREATE: true` request could
    only ever be matched by another creation request. `TEST-SEQ` and labels stay.
  - The adopted id is taken VERBATIM (no trimming): it is both the condition value
    and the header on the stored request, and `ConditionEvaluator` compares header
    values byte-for-byte, so trimming one side left a test unable to match its own
    recorded request. `HeaderUtils.put_header_case_insensitive/3` collapses every
    case-variant, so a row already holding the header twice stops carrying a stale
    second value.
  - ⚠️ The one thing this did NOT settle is split out as its own open item
    ("Generated test ids defeat the staleness relevance gate", above).
  - RESOLVED 2026-08-29 (credential headers): the four surfaces copying
    `Authorization`/`Cookie` into `tests.request_headers` verbatim is now the
    ONLY behavior — `AutoMockCreator.strip_sensitive_headers/1` and its
    hardcoded six-name list are DELETED, so all five producers agree. Decision:
    what is too sensitive to store is the tenant's call and is already owned,
    once, by `DataRedactor` at record time (destructive, pre-storage) with
    `DataMasker` deciding what the UI shows. That ordering is deliberate, not
    incidental: `streaming/recording.ex:865` redacts specifically because "the
    synchronous thin view handed to auto-mock creation consumes this map
    directly". Redaction always runs before a mock or spy can exist, so there is
    no later moment at which filtering could add anything; a sixth rule in auto mode only made
    it disagree with the operator-driven surfaces about the same exchange while
    protecting nothing the source row did not already hold. Rejected
    alternatives: (a) strip on mocks/spies using `DataMasker.sensitive_key?/2` —
    that predicate SUBSTRING-matches ("auth" hits `X-Author`, "private" hits
    anything containing it), fine for a password field, too destructive for
    deletion; (b) strip everywhere including probes — `ProbeExecutor` REPLAYS
    `tests.request_headers` to `target_url` (`probe_executor.ex:234`), so that
    breaks every probe built from authenticated traffic.
    ⚠️ Known consequence, accepted: tests are NOT retention-managed (retention
    covers the traffic tables only), so a credential in a test outlives the
    window governing the exchange it came from. Redaction is the answer for a
    tenant that cares.
  - RESOLVED 2026-08-29 (fifth header list): `tests_live/editor.ex` no longer
    keeps its own copy — both its `filter_illegal_headers/1` and
    `valid_header_name?/1` call the new public `TestFromExchange.reserved_header?/1`
    (proxy-managed names + the `reactive-proxy-*` prefix, one downcased check),
    which `response_headers/1` uses too. `AutoMockCreator` remains a fifth params
    builder (it shares `TestIdHeader` and `default_labels/2`, not the builder).
- [x] Add an "HTTP/2 Connection Acquire" latency tile to the Live Monitor Metrics tab
  - DONE 2026-08-29 (uncommitted): `H2ConnectionHolder.acquire/5` now emits
    `[:reactive_proxy, :streaming, :h2_holder, :acquire]` (`%{duration}` µs +
    tenant/host/port/scheme/`result`) around the whole span — registry fast path
    AND coordinator wait + dial. `PerformanceMetrics` samples successful acquires
    into `h2_acquire` (failures excluded, parity with the H1 checkout tile),
    persists `h2_acquire_latency_{avg,p95,max,samples}` on
    `performance_metric_snapshots` (migration `20260829075603`), and the Metrics
    tab renders the tile right after "HTTP/1.1 Pool Checkout". Also in the
    load-report timing summary / Observatory as `h2_acquire`.
  - Context: the Latency Metrics section has "HTTP/1.1 Pool Checkout" (NimblePool connection acquire) but no H2 equivalent, because H2 multiplexes streams over one held connection (`H2ConnectionHolder`) — there's no per-request pool checkout.
  - What: emit a telemetry duration for acquiring/establishing a holder connection (and/or opening a stream) on the streaming H2 path, aggregate it in `PerformanceMetrics`, and render a tile next to Pool Checkout. Different concept from H1 checkout — it's connection establishment + stream open, not per-request pool acquisition.
  - Note: the legacy outbound H2 connect metrics were removed with the dead Mint-pool dashboard sections, so this is net-new instrumentation on the holder path.
- [x] (PR #63 review, low-sev — left open as tracked) `h1_connection_pool.ex:~50` — `acquire/5` returns a pool pid via `Registry.lookup`, then `transaction/3` does `NimblePool.checkout!` as a separate step. If `stop_tenant/1` tears the pool down in that window, `checkout!` exits `{:noproc,_}`. Handled gracefully today (clean 502 / RST_STREAM, no crash), so low priority. Fix if it recurs: one-shot re-acquire+retry on `:noproc` in `do_transaction`.
  - DONE 2026-08-29 (uncommitted). Key finding: `NimblePool.checkout!/4` only
    exits on a dead pool BEFORE it hands over a worker (it demonitors the pool
    before running the fun; check-in is a plain `send`), so `{:error, :noproc}`
    from `transaction/3` always means the exchange fun never ran and nothing went
    upstream. `transaction/3` now (a) converts exits raised INSIDE the fun to
    `{:error, reason}` so a dead GenServer/call-timeout in the exchange can't
    masquerade as `:noproc`/`:pool_full`, and (b) collapses every pool-side
    checkout exit (`:noproc`, `:shutdown`, `:killed`, crash reason) to
    `:noproc`. `H1PoolForwarder.run_transaction` re-acquires once and retries;
    `H2ToH1Translator` already did but only for idempotent methods — the
    "indistinguishable" premise was wrong, so the gate (and the
    `{:noproc, :exchange_state_unknown}` failure) is gone.

## Database
- [x] UUIDv7 codegen cycle: Observatory tables
  - (Also closes the older "Migrate Observatory tables … to UUIDv7" entry that sat
    under Proxy/Backend → Database. Its premise was wrong: these tables are not
    partitioned and `LimitDefaultDateRange` never applied to them, so there is no
    pruning to enable — see the note below.)
  - DONE 2026-09-05: the five Observatory resources (`test_runs`, `test_results`,
    `performance_metrics`, `schedules`, `targets`) are `uuid_v7_primary_key`;
    migration `20260905154611` switches each table's id default from
    `gen_random_uuid()` to native `uuidv7()` (non-partitioned, so a plain
    `modify :id` per table — no snapshot trickery). Applied to the TEST db; dev
    is the user's. Existing v4 rows stay v4 forever (no retention on these
    tables) and load fine — the `uuid_v7` type is non-strict — so any future
    id-range filter must tolerate pre-cutover rows. Gain is insert locality on
    the PK index, mostly `observatory_performance_metrics`; not time pruning.
  - Earlier parts landed in 83b9e0ca (2026-08-22): `performance_metric_snapshots`
    /`passthrough_stats` cleanup, `Repo.min_pg_version` 18 so codegen emits
    `uuidv7()` (was the DROPPED `uuid_generate_v7()`), snapshots reconciled via
    no-op `20260822073127`. Side effect kept: `merge_upsert?` gates on PG ≥ 17,
    so `Notification :create` / `InstanceRegistry :heartbeat` upserts render
    `MERGE` (`upsert_with_merge?: false` restores ON CONFLICT).
- [x] Four aggregates still read traffic tables unbounded (spun out of the traffic-table
  time-range rule, 2026-09-02) — DONE 2026-09-05: all four deleted (nothing loaded them;
  the connection pair was not even public, every consumer reads the stored
  `total_request_count` counter)
  - `RequireTimeRange` cannot protect aggregates: `count`/`max` over a relationship never
    run a read action, so no preparation sees them. `ProxyUser.total_requests`/`last_used_at`
    were converted to bounded calculations (24h, id-pruned) for exactly this reason, matching
    `ProxyIpAddress`. Still unbounded: `Tenant.http_exchange_count`, `Tenant.certificate_error_count`
    (full counts over a tenant's whole partition set; unused in lib/ but `public? true`, so
    JSON:API/GraphQL can ask for them) and `Inbound/OutboundConnection.request_count`
    (join column is indexed, so an index probe per partition rather than a scan — much cheaper,
    but still every partition).
  - Options per aggregate: delete it (nothing in lib/ loads the tenant pair), or convert to a
    bounded calculation like the two proxy-identity ones. A `filter expr(created_at > ago(...))`
    on the aggregate is NOT enough — the partition key is the UUIDv7 id, so a timestamp filter
    bounds the answer without pruning the scan.
- [x] Fix misleading `http_exchanges` protocol column naming (DONE 2026-08-22, uncommitted: column + attribute + all readers/writers/tests renamed to `upstream_protocol`; legacy recorder never set it — constant "HTTP/1.1", correct since legacy forwarding is H1-only). `protocol_version` was NOT a generic "request/response version" (as its description in `http_exchange.ex:712` claims) — on the streaming path it's assigned the **upstream** protocol (`streaming/recording.ex:430,451` → `protocol_version: upstream_protocol`), paired with `client_protocol` (the inbound side, `recording.ex:394`). The Observatory "Protocol Flow" line reads them as exactly that Client→Upstream pair. Rename the column to `upstream_protocol` to mirror `client_protocol`, and fix the schema description. Before relying on it, verify the legacy `http_proxy_server.ex` recording path stamps it with the same "upstream" meaning (not the request's HTTP version) — possible cross-path inconsistency.
  - ~~Related: remove the redundant/incoherent `forwarding_mode` field~~ **DONE (2026-05-29)** — attribute + Postgres column dropped (`20260529093008_drop_forwarding_mode`), all writers removed, Observatory now derives topology in `protocol_flow/1`, ~13 system tests + 1 unit test updated. Mock is NOT derivable from protocols (records `protocol_version "HTTP/1.1"` like a real forward) — the reliable mock signal is `test_executed`/`executed_test_id`. See `docs/FORWARDING_MODE_CLEANUP_PLAN.md`. The `protocol_version → upstream_protocol` rename above is DONE 2026-08-22.
- [x] Wire up compiled-module pruning — nothing ever deletes old compiled rule/test versions
  - DONE 2026-08-29 (uncommitted): option (b). `ReactiveProxy.CompiledVersionPruner` runs from `DataCleanupWorker` on the per-tenant tick, bounded by the new tenant setting `compiled_versions_to_keep` (Storage/Retention tab, MCP `update_tenant_retention`, JSON:API, export; default 200, 0 = keep all; not gated). Per kind (rules / mocks / spies) the newest N survive PLUS the active version PLUS every version pinned on a proxy user (`rule_version`/`mock_version`/`spy_version`) — the caveat below is enforced, not assumed. `available_versions` / `available_versions_by_type` are re-derived from the surviving rows after each prune. Migration `20260829074108`. (c) is just the first cleanup tick: System Test drops 7,922 → ~200.
  - Now: `RoutingRules.Storage.cleanup_old_versions/2` (`keep_count \\ 10`, delegating to the `:cleanup_old_versions` action on `RoutingRules.Resources.CompiledModule`) has **zero callers** in `lib/` or `test/`. Same for `Testing.Resources.CompiledTestModule`'s `cleanup_old_versions` / `cleanup_old_versions_by_type`. No worker touches compiled modules — `data_cleanup_worker.ex` covers exchange retention only. The capability was built and never called.
  - Measured 2026-08-16 (dev DB): `compiled_rule_modules` **7,945 rows / 185 MB** — System Test 7,922, customer tenant 22, Load Test 1. Every listed version has a real module row (no orphans); `rule_compilation_status.available_versions` mirrors them exactly. The system-test suite compiles rules on every run, so it grows without bound. NB `pg_stat_user_tables.n_live_tup` reports "43" here — a stale estimate, use `COUNT(*)`.
  - Why it bit: the proxy-users tab rendered one `<option>` per available version **per row** — 7,922 × 30 users = 237,660 options (~10 MB of HTML), rebuilt on every `stream(:proxy_users, …, reset: true)`, which froze the browser renderer for ~a minute after each delete. Mitigated in the UI (versions capped to the newest 25 in `load_version_data/2` + `version_options/2` re-adds a row's pinned version), so this item is now about the underlying growth, not the symptom.
  - Options: (a) call `Storage.cleanup_old_versions/2` after each successful compile — self-limiting, smallest change; (b) add it to `DataCleanupWorker` behind a per-tenant retention setting, consistent with the other retention knobs; (c) one-off prune to reclaim the 185 MB now. (a)+(c) or (b)+(c).
  - ⚠️ Caveat: naive "keep newest N" is NOT safe on its own. `compilation_status.active_version` must stay inside `available_versions` (validated at `compilation_status.ex:165`), and proxy users can pin `rule_version`/`mock_version`/`spy_version` to an old version — pruning a pinned version silently breaks that user's routing. Any pruning must preserve referenced versions.

## Testing Infrastructure
- [x] Fix pre-existing `mix test --only integration` failures. **GREEN 2026-08-23: 339 passed / 1 skipped / 0 failures** (was 6/338 on 2026-08-22, and 40/193 on 2026-05-31 at `8b2f6701`). All five originally-listed causes stay fixed:
  - [x] **Stale schema reference** — `connection_partition_test.exs` inserted `scheme:` into `outbound_connections`, renamed to `connection_type` by `20260208075139`. Also swapped the dead `pool_type: "mint_http2"` for `:streaming_h2_holder`.
  - [x] **"Partition setup"** — NOT a missing helper. The traffic tables are range-sub-partitioned on the **UUIDv7 timestamp prefix**, and the test minted ids with `Ecto.UUID.generate()` (v4), whose random "timestamp" bits land outside every week partition → `check_violation: no partition of relation … found for row`. Fixed by generating `Uniq.UUID.uuid7()`, matching what the app writes. File is now 15/15.
  - [x] **`routing_rules.tenant_id` is a real FK now** (added by the tenant-deletion work) — `port_routing_test.exs` and `wildcard_matching_test.exs` both fabricated `tenant_id = Ecto.UUID.generate()` in setup, so all 16 tests died at `Invalid value provided for tenant_id: does not exist`. Both now create a real tenant via `TestHelpers.create_tenant/0`.
  - [x] **`execution_time_ms` → `execution_time_us`** — `rule_execution_partition_test.exs` still wrote the old field name (`NoSuchInput`).
  - [x] **Silent pass uncovered** — `port_routing_test.exs` "logs execution details" passed a bare boolean to `assert_eventually/1`, which only retries on a *raised* assertion; the first poll returned `false` and the test passed having asserted nothing. Made real (`assert [execution] = executions` + per-field asserts) — and it then failed for cause: `RoutingRuleEngine.save_rule_executions/3` writes via `TrafficRepo` from a `Task`, whose sandbox transaction the reading side (Ash on `Repo`) cannot see. Fixed with a `traffic_repo/0` indirection reading `Application.get_env(:reactive_proxy, :traffic_repo, TrafficRepo)`, pointed at `Repo` in `config/test.exs` — the same escape hatch already used for `:search_repo` / `Timeline.repo/0`. A process-dictionary override cannot work here because the write happens in a spawned `Task`.
  - [x] **The last 5 — the `flunk("T009…T012")` placeholders — are WRITTEN** (2026-08-23, uncommitted). They live in `test/reactive_proxy/proxy/streaming/h2_holder_codec_dispatch_test.exs` (the old note said `test/integration/`, which was wrong). The file moved to `use ReactiveProxy.DataCase, async: false` + `@moduletag :use_traffic_repo`: the codec runs in a spawned process, so it needs the *shared* sandbox owner, and the recording buffers write via TrafficRepo.
    - Harness: loopback socket pair + hand-rolled H2 client (SETTINGS exchange, HPACK pair threaded per connection — a fresh codec per request desyncs both sides' dynamic tables) against a real Bandit upstream whose plug **reports every request it serves back to the test process**. That makes "the mock fired before upstream was contacted" a positive assertion (`refute_receive {:upstream_hit, _}`) rather than something inferred from a body a live upstream could also have produced.
    - ⚠️ **The non-obvious prerequisite:** body-condition matching (Phase B) only engages when `handle_connection/2` is handed `streaming_decision: %{inspection_buffer: :allocate, inspection_cap_bytes: N}`. Production threads this in from `PathSelector`; every other `h2_holder_codec*_test.exs` leaves it nil, which is why none of them defer. Without it the body-matcher tests silently forward upstream instead.
    - ⚠️ **A URL-only mock always shadows a body-matcher mock on the same path**, because `match_before_dispatch/3` runs at HEADERS time with `body = <<>>` and any match there is served immediately — deferral only happens on `:no_match`. So the over-cap test cannot be "two mocks, same path, watch the winner change with the cap"; that shape passes regardless of the cap. It instead sends an over-cap POST to a path where only the body matcher lives (asserting it does NOT fire and the upstream gets the full body) and then a second stream on the SAME connection to a URL-only mock (asserting URL matching still works and the over-cap stream did not poison the connection).
    - All five were **mutation-checked**: removing the mock, removing the rule, dropping `streaming_decision`, and widening the cap each make exactly the intended test fail. They pass first try otherwise, which for tests this involved is worth not trusting on its own.
    - The hand-rolled H2 client now lives in **`test/support/h2_test_client.ex`** (`ReactiveProxy.H2TestClient`: `connect/2`, `send_request/4`, `read_response/2`, `recv_content_frame/1`, `start_bandit/1`, `loopback_pair/0`, …) — this file is its first consumer. The other six `h2_*` test files still carry byte-identical private copies (`loopback_pair` ×6, `encode_frame` ×11); migrating them is mechanical and was left out of scope.
  - ⚠️ **Flaky (not a failure to chase):** `upstream_mtls_handshake_test.exs` "H2 connector: same classification through the holder acquire" failed once in the 2026-08-22 full run with `:einval` instead of `{:client_cert_required, host}` — the 0ms alert-harvest recv loses the race under suite load. Green in the 2026-08-23 full run and 3/3 when the file runs alone.

## Maybe/Future Ideas
- [x] Add auth info to each exchange and save it in the database. The idea is that we should see the auth and then "connection" path. Did we originate from CONNECT or CONNECT h/2
  - DONE (verified 2026-08-22). Storage: `http_exchanges.auth_method` / `auth_ip` / `proxy_user_id` + `inbound_connection_id`. Presentation: the exchange detail renders Auth Method / Auth IP, a Transport subsection with the client→upstream `protocol_flow` + ALPN, and "show connection" links to the inbound/outbound rows (`http_exchange_components.ex:632`, `:2149`); the connection card shows auth method, client cert and CONNECT-MITM-vs-cleartext-tunnel origin (`connection_components.ex:180`).
- [x] Add support for mTLS authentication? — DONE both directions: inbound client certs on the proxy port (feature 029 secure forward proxy, `SSL.ProxyClientCertificate` + `Proxy.SecureIngress`, `docs/SECURE_INGRESS.md`) and outbound identities presented to upstreams (feature 028, `SSL.UpstreamClientCertificate`, `docs/UPSTREAM_MTLS.md`).
- [x] Create a local proxy forwarder app … Maybe we should write it in go or rust? — DONE in Go: `reactive-proxy-secure-relay` (`~/projects/go/reactive-proxy-secure-relay`), a 1:1 byte relay with a pinned cert + mTLS to the proxy, and its own channel-auth preamble (feature 030, ALPN `rpsr/1`).

## Earlier
- [x] Suppress Sobelow false positives via `.sobelow-conf` (set threshold/exit to medium, ignore Config.CSP/HTTPS — CSP via custom `PutCspHeaders` plug, HTTPS via `force_ssl` in runtime.exs; inline `# sobelow_skip` for `CertificateController.download/2` config-driven path)
- [x] Gate variables behind `:variables` licensing flag — Variables tab + tab content in tenant show, Environment selector in test editor, scenarios environment selector, all 5 MCP actions (`list_variables`, `get_variable`, `create_variable`, `update_variable`, `delete_variable`), and `Variable` Ash resource policies for JSON:API. New `ReactiveProxy.Policies.FeatureEnabled` reusable check.
- [x] In load and system test send http headers to tell the test name or load test scenario other settings
- [x] Unify style for hover over collapsed views — added global `button { cursor: pointer }` rule in `assets/css/app.css` (Tailwind v4 preflight leaves buttons with default cursor)
- [x] (Cleanup) Removed dead `MintHttp2Pool` `:pool_info`/`:data_sent`/`:streaming_pool_info`/`:inline_pool_info` flow-control machinery + stale comments from `http_proxy_server.ex` (commit `a76117b1`). No-behaviour-change — branches were inert; holder does its own flow control. (Follow-up audit still open under Proxy/Backend → Features.)
- [x] Deleted orphaned legacy-retirement test files (2026-05-31) — commit `41b82e89` (Phase E, T072+T077) deleted `MintPoolHttpClient` and `HttpClientAdapter` but left their test files behind (caused all 12 `--only network` failures + 9 integration failures). Deleted `mint_pool_http_client_test.exs`, `mint_basic_test.exs`, `ssl_verification_test.exs` (cert-verifier behavior stays covered by `test/unit/ssl/certificate_verifier_test.exs` + `certificate_error_test.exs`); fixed the stale `MintPoolHttpClient` comment in `pool_recreation_test.exs`. `--only network` now 0 failures.
- [x] Renamed the 36 `byte_faithful_*` system tests → `streaming_*` (2026-05-31; folded into the existing `streaming_*` convention; `:byte_faithful`/`:byte_faithful_h2` moduletags → `:streaming`; helper `ByteFaithfulHelper` → `StreamingRawUpstreamHelper` in `streaming_raw_upstream_helper.ex`). These are living byte-fidelity tests, not orphans. Awkward case `byte_faithful_streaming_test` → `streaming_large_upload_test`. NOT touched: load_test `byte_faithful` mode/helper, `scripts/tag_byte_faithful_incompatible.exs`, `docs/BYTE_FAITHFUL_FORWARDING.md`, and historical `*_forward.ex` comments.
- [x] **XPath Namespace Wildcard Support**: Auto-convert `/*:element` and `//*:element` to `/*[local-name()='element']` in `ReactiveProxy.XPathUtils.normalize_namespace_wildcards/1`, wired into `TestMatcher` and tests editor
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
- [ ] Remove the docs superseded by the internals guide (`docs/internals/`)
  - The guide is self-contained and no longer points at these. Each is a
    design or implementation write-up whose mechanism the guide now describes;
    check nothing still open in them is lost, then delete them and update the
    CLAUDE.md pointers: `docs/WS_RECORDER_DROP_RETHINK.md` (recording chapter),
    `docs/GENERIC_STREAM_BUFFER_DESIGN.md` (observability),
    `docs/COMPILED_RULE_MATCHING.md` (interception),
    `docs/MULTI_INSTANCE_DEPLOYMENT_PLAN.md` (multi-instance),
    `docs/BODY_MUTATION_DEPRECATION.md` (interception).
  - Operator and reference docs stay: `METRICS.md`, `SYSTEM_NOTIFICATIONS.md`,
    `REVERSE_PROXY.md`, `MCP_README.md`, `STORAGE_CONFIGURATION.md`,
    `FREE_MODE.md`, `LICENSED_FEATURES.md`, `AUTO_MOCK_HEADERS.md`,
    `TEST_STALENESS.md`, `CONFORMANCE_FINDINGS.md`, `LIVEVIEW_PERFORMANCE.md`
    and `load_test/TUNING.md`. The guide covers their mechanism; they cover
    setup and day-to-day use.
- [x] Internals guide: four statements contradict the code (found in the 2026-09-06 docs audit) — DONE 2026-09-06, all five corrected in the chapters; the recording-pipeline diagram regenerated
  - `recording.adoc` "Backpressure" (and the glossary's "Never drop") describe
    producers blocking at a high watermark until the drain crosses low-water.
    Nothing blocks: `ExchangeBuffer.buffer_insert/3` and the WS message buffer
    are bare `:ets.insert`, both moduledocs say "never blocks ingest", and
    `Telemetry.RecordingBufferDepth` is explicitly observe-only (warns at
    depth 5_000, controls nothing). `docs/WS_RECORDER_DROP_RETHINK.md` records
    the L4 watermark as parked after measurement — keep that doc until the
    chapter says the same.
  - `tenancy-and-auth.adoc` says each rate-limit transition is written as a
    `RateLimitEvent`. `RateLimitEventLogger` has zero callers; the manager's
    three event helpers are `Logger.debug` stubs ("Will be implemented in T019",
    `rate_limit_manager.ex:604-622`). Either state that, or wire it.
  - `interception.adoc` says compiled test matching "falls back to
    interpretation". A compiled `{:error, :no_match}` is final; interpretation
    runs only on `{:fallback, :interpreted}` = no compiled module
    (`test_matcher.ex:609-616`; its own moduledoc line 14 is stale the same way).
  - `streaming-path.adoc` says inline body *assertions* set
    `body_inspection_required`. Only conditions do — an assertion runs after a
    match and the codec captures that one body lazily
    (`tenant_flags.ex` moduledoc "Body inspection sources").
  - Minor: the appendix lists `MAILGUN_API_KEY`/`MAILGUN_DOMAIN`, which exist
    only in a commented-out block of `runtime.exs`; nothing reads them.
- [ ] Internals guide: verified mechanism the chapters lack (mined from the 60
  docs deleted 2026-09-06; every item was checked against `lib/` at that time)
  - streaming-path: StreamBudget admission — recovery targets 75% and is capped
    at 85% of the last level a decrease fired at; `claim_stream/1` refuses only
    above `max(budget, Σ advertised max_concurrent_streams)` read from the
    `Http2HandlerRegistry` values; post-decrease grace window ≤10 ticks;
    fair-share divisor is a 30 s-decaying peak connection count with 70%
    headroom; early claim release at END_STREAM through the single
    `release_when_end_stream/3` choke point (`stream_budget.ex:190-201,
    914-937, 1240-1290`; `h2_holder_codec.ex:5603-5625`).
  - streaming-path: the TLS connect gate — every outbound `:ssl.connect`
    serialises through OTP's singleton `tls_connection_sup`; the gate is a
    pid-keyed ETS slot table (48 slots, 20 s wait) because an `:atomics`
    counter's `after` release never ran under `Process.exit(:kill)`;
    saturated waiters sweep dead holders' rows; shed maps to 503 /
    REFUSED_STREAM (`h1_connection.ex:780-832`). NimblePool is FIFO, so a
    cold pool round-robins all workers before reusing a warm one, and
    `H1PoolSweeper` tears down whole pools at 60 s.
  - streaming-path: bridge operator controls — tri-state
    `streaming_bridge_h2_to_h1` / `_h1_to_h2` (`:auto|:force_on|:disabled`) and
    `bridge_refusal_action` (`:error|:retry_on_h1` ⇒ RST_STREAM
    HTTP_1_1_REQUIRED, H2-inbound only); app-env fallback applies to
    UNCACHED tenants only (`settings.ex:262-285`); every refusal is recorded
    as a failure exchange row; policy refusal is 403, `:disabled` is 502/RST
    (`tenant.ex:797-825`, `h1_pool_forwarder.ex:3245-3322`,
    `h2_holder_codec.ex:4457-4491`). Under `protocol_bridging: :explicit` a
    cross-protocol key in `allowed_protocol_bridges` auto-engages the bridge
    (`explicit_cross_protocol_allowed?/3`). `bridge_key` hardcodes inbound
    "HTTP/1.1", so TLS-in and cleartext-in key identically (documented as
    intentional in `bridge_policy.ex:196-207`).
  - streaming-path: keep-alive safety — TE+CL refused, duplicate TE refused,
    non-final chunked coding refused, bytes coalesced after a bodyless
    response head mark the connection `discard?`, translator aborts on
    Content-Length overflow (`h1_pool_forwarder.ex:2458-2475`,
    `h1_connection.ex:414-425`, `h2_to_h1_translator.ex:545-552`).
  - streaming-path: H2→H1 request-side credit-on-ack (codec marks DATA
    unacked, translator acks after the blocking H1 write, codec credits on
    `{:ack_recv, n}`); H2→H2 uploads withhold only the stream-level
    WINDOW_UPDATE via `holder_flow_paused`; holder send caps 16 MiB per stream
    and 4× aggregate, `:send_queue_overflow` aborts only the queuing stream;
    `open_stream`/`send_trailers` are synchronous 30 s calls from inside the
    codec loop while DATA is a cast (`h2_holder_codec.ex:413, 3213-3217,
    5041-5045, 5142-5147`; `h2_connection_holder.ex:88-95, 678-751`).
  - streaming-path: H2 correctness traps — peer SETTINGS_HEADER_TABLE_SIZE
    resizes the encoder only; padded DATA credited at full frame size;
    `closed_sids` carries three flavours (`:we_reset` ignore, `:peer_reset`
    stream error, `:completed` CONNECTION error) in a bounded FIFO with
    `evicted_sid_watermark`, and `:completed` is claimed only once the client
    finished its request half; RST_STREAM(NO_ERROR) after a response whose
    request half is still open; coordinator `idle_gen` guards a stale
    `:idle_terminate`; codec monitors holder pids and aborts only that
    holder's streams; `available_send/2` clamps a DATA chunk to
    min(stream, connection) window; router validates PRIORITY (stream 0,
    self-dependency) and runs the CONTINUATION interleave check on frames it
    skips; HPAX raises map to COMPRESSION_ERROR and nil static-table values
    to "" (`h2_hpack_codec_pair.ex`, `h2_frame_router.ex:209-225, 336-340,
    453-474`, `h2_flow_control.ex:119-129`, `h2_holder_codec.ex:350-372`).
  - streaming-path: REFUSED_STREAM vs INTERNAL_ERROR mapping — `:no_capacity`,
    `:goaway`, `:pool_full` and `:connect_gate_timeout` become REFUSED_STREAM
    because no upstream request was sent (`h2_holder_codec.ex:4171-4180`);
    per-connection `advertised_max_streams` is deliberately unenforced
    (`:3411-3440`); the H1→H2 bridge retries REFUSED_STREAM once under strict
    preconditions (`h1_to_h2_translator.ex:457-484`).
  - streaming-path: h2c upgrade — `HTTP2-Settings` is decoded but never
    applied (`decode_http2_settings/1` has no caller); `streaming_decision`
    and `auth_info` are threaded into the codec or body-matcher mocks silently
    never fire; the preface read is a 5 s blocking recv (`h2c_upgrade.ex`).
  - streaming-path: WebSocket — request line rewritten to origin-form; a
    non-101 upstream head is forwarded verbatim so 426/401 flows work;
    verifier error fails closed; `upstream_recv`/non-101 map to 500, dial
    failure to 502; port-less Host on a TLS inbound defaults to 443
    (`websocket_upgrade.ex:277-280, 390-392, 599-621, 684-688`).
  - streaming-path: what each H1 grammar module actually checks and the
    "validate RAW bytes, enforce caps on the ASSEMBLED head" invariant
    (`H1Grammar.trim_ows/1` is SP/HTAB only because `String.trim/1` eats
    CR/FF/VT); `H1ChunkedDecoder` is the shared body framer for BOTH
    directions (refusal is 400 request-side, 502 response-side) with its
    4 KiB/16 KiB caps and trailer-section refusal.
  - streaming-path: the three known open conformance behaviours as
    invariants — F6 `Connection`/`Keep-Alive` forwarded to a pooled upstream
    (`@upstream_strip_request_headers` strips only proxy-*), F14 a forward
    `http://` dial takes h2c prior knowledge with nothing to fall back from
    (`bridge_auto_engages?/4` has three conditions), F24
    `send_error_response/5` hardcodes `Connection: keep-alive` on closing
    errors.
  - inbound-lifecycle: the H2 peek loop is a second minimal H2 endpoint that
    exists to learn `:authority` before `H2HolderCodec` (1:1 with an upstream
    authority) can start — server SETTINGS first, everything before the first
    HEADERS answered there, a frame merely ignored is one nothing ever
    answers; absolute-URI `:path` deferred to the holder; self-loop
    `:authority` overridden from Host or refused; registers a `{:http2,
    self()}` shutdown target (`http2_handler.ex:205-262, 346-421, 462-500,
    859-900`).
  - inbound-lifecycle: why the passthrough tunnel is ONE process — the
    previous three-process shape measured 43% overhead at 2000 tunnels from
    scheduler contention; the loop is transport-generic so the TLS leg's
    CONNECT shares it (`connect.ex:2124-2191`).
  - inbound-lifecycle / tls: inbound MITM sets `session_tickets: :disabled`
    because `:ssl.handshake/3` on an upgraded socket creates only a
    `session_id_tracker`, while outbound dials use `:auto`
    (`connect.ex:947-976`, `tls_config.ex:178-181`). The secure-ingress
    per-listener tracker exists for the same reason; `stateless_with_cert`
    restores the leaf so the fingerprint match re-runs on every resumed
    connection; 0-RTT never enabled (`session_tickets.ex`).
  - inbound-lifecycle / multi-instance: the PROXY-header trust boundary —
    with `PROXY_PROTOCOL_ENABLED` the listener believes the header
    (`http_proxy_server.ex:2875`), so a directly reachable port lets anyone
    forge `PROXY TCP4 127.0.0.1 …` and impersonate an IP-authorised proxy
    user; only v1 is parsed; ports must be reachable only from the LB.
  - inbound-lifecycle: `max_pending_handshakes` is 1000 not 500 because on
    the TLS leg the token spans the whole handshake; intercepted tunnels are
    not SSRF-checked at CONNECT time and the leaf is minted before any dial,
    so an authenticated client can mint one cert per never-resolving
    hostname, bounded only by the tenant quota (`secure_ingress.ex:1458,
    1742-1770`).
  - inbound-lifecycle: timeout precedence — `:inbound`/`:outbound` env
    overrides, then `:proxy_defaults` with an `inbound_`/`outbound_` prefix
    (`proxy_helpers.ex:23-45`).
  - recording: body storage decision order — `body_max_size_bytes` (0 =
    unlimited) REJECTS with `{:error, :body_too_large}` rather than spilling;
    `<= threshold` inline (a `BodyTee`-truncated body arrives exactly at
    threshold, so `already_truncated` must be honoured or the row lies about
    completeness); file only for `should_store_to_file?/2` domains, else
    truncate; the inline threshold is cached in `:persistent_term` by
    `HttpProxyServer.init/1`; the inline/file decision uses the DECODED size
    while `size` reports the wire size (`body_storage.ex:15-27, 170-212`).
  - recording: `within_storage_root?/1` — body file paths sit in
    API-writable columns, so a path read back from the DB is untrusted input
    and every read/delete gates on it; changing `BODY_STORAGE_DIR` makes old
    bodies unreadable by design; compare is expanded-string, no realpath
    (symlink gap). MCP `save_to_file` resolves with `Path.safe_relative/2`
    under `mcp_export_dir`. `date_dir/3` is the single function every writer
    AND `Partition.FileCleanup` use — the leak the guide mentions happened
    when the layouts drifted.
  - recording: the three timing stamps — `response_time_us` = now −
    `started_mono` at emit, and `start_stream/1` accepts `:started_mono` so a
    mock's delay is inside it; `first_byte_mono` is first-write-wins in
    `capture_response_headers/2` on every path (trailers/re-entry never move
    it); `request_last_byte_mono` is last-write-wins, so one-shot capture
    sites must pass `at` or the value inflates (`streaming/recording.ex:76-92,
    163-203, 265-325, 899`).
  - recording: connection rows — carry in process state, write at close,
    mid-life flush only for values operators need live; `maybe_add_stat`
    skips nil AND 0 while `maybe_add_field` skips nil only (nil = never
    happened); `proxy_user_id` deliberately has no FK so async inserts
    survive user deletion; `tls_session_resumed` is recorded on both rows.
  - recording: exchange topology derivation — mock ⇒ `upstream_protocol` nil,
    bridge ⇒ `client_protocol ≠ upstream_protocol`, WebSocket ⇒ status 101;
    the reliable mock signal is `executed_test_id`.
  - recording / observability: the default recording flushers (2 × 10)
    exactly equal the default TrafficRepo pool (20), and `db_*_queue_timeouts`
    is the only lost-work signal; `metric_snapshots` has no unique index on
    `(tenant_id, snapshot_at)` because PostgreSQL will not propagate it into
    RANGE sub-partitions without the partition key.
  - interception: rules have NO runtime enabled toggle — disabled rules are
    filtered at compile (`rules_compiler.ex:203`), so a toggle needs a
    recompile, while tests use the `TestsRuntime.test_enabled?` ETS overlay;
    `runtime_toggling: false` forces `include_disabled: false` and the module
    exports `runtime_toggling?/0`, applied only when present so older modules
    keep the overlay. Rule cascade re-derives match slots from the
    TRANSFORMED request and resumes after the matched index; identical heads
    share one clause; `RoutingRuleMatcher.compiled_*` are frozen API called by
    stored bytecode across releases. Rule mutations rebuild the H1 head while
    restoring each surviving header's wire case from the raw `headers_block`
    (`h1_pool_forwarder.ex:1485-1493, 1641`).
  - interception: body-matcher defer-upstream — `inspect_body_then_forward/2`
    buffers the whole body and runs the matcher before ANY upstream contact; a
    no-mock forward replays from `parsed.prebuffered_body`, which is what
    makes the head-send retry safe (`h1_pool_forwarder.ex:587-610, 979`).
  - interception: the control-header set has a single source
    (`TestMatcher.control_headers/0`) and the label rule is
    `starts_with?("REACTIVE-PROXY-") and not control`; body ASSERTIONS cost
    nothing tenant-wide (`capture_request_body_for_assertions/4`) while a
    body CONDITION forces InspectionBuffer for the whole tenant; UPDATE
    re-baselines in place and never upgrades presence→value; unreadable
    `MAX-DEPTH` ⇒ refuse; `Reactive-Proxy-Test-Report` folds the entry verdict
    into `calls["0"]`. Body-mutation compile refusal is all-or-nothing: one
    lingering rule fails the tenant's whole rule set (`rules_compiler.ex:67-95`).
    Spy crash reports `:failure`, never a false success; response rule
    transforms fail open. File-backed mock bodies are served chunked in
    64 KiB pieces.
  - interception: staleness — endpoint templates (value-shape promotion,
    first-segment/adjacent/`api`/`v\d`/date vetoes, OData keyed segments);
    the parent-witness rule (a sample counts for a path only if it carried
    the path's parent container, `body_paths.ex:93-101`); gate cap 100
    newest-first, drift pool 1000, only non-mock-answered exchanges sampled;
    scheduled fan-out no-ops without `:advanced_staleness`, on-demand is free.
  - interception: auth-profile token fetches go THROUGH the proxy with
    `InternalAuth.issue(tenant_id, record_exchange: true)`, so the
    form-encoded `client_secret`/`password` lands in `http_exchanges` unless
    `mask_body_patterns` (default `[]`) is configured; cache key
    `{tenant, profile, environment}`, valid while `now < expires_at − 30 s`,
    missing `expires_in` ⇒ 300 s, single-flight, failed fetch negatively
    cached 30 s; the `auth_profiles` license gate lives in
    `AuthHostMatcher.match/2` because the runtime path runs
    `authorize?: false`.
  - tenancy-and-auth: disabled-tenant enforcement — every surface refuses a
    disabled tenant as an UNKNOWN subject (407 / unknown fingerprint / 421 /
    missing tenant) at identity establishment: `Authenticator.active_ip_query`
    and `verify_from_database`, `ProxyClientCertStore` loader, `SiteCache`,
    `AshJsonApiRouter.validate_tenant_enabled` (tenant-management routes
    exempt so re-enable works), `McpSessionTenant.refuse_disabled_tenant`
    (MCP cannot re-enable). The basic-auth cache holds only the Bcrypt result
    and `proxy_user_status/1` re-checks on EVERY cached hit with three
    outcomes — `:unknown` (DB down) serves the cached entry (`authenticator.ex
    :470-560`) — which is why disabling is immediate for basic auth but
    TTL-bound for IP auth. `RefreshAuthCachesOnDisabledChange` RELOADS the
    tenant's IP rows rather than deleting them, because the miss path refuses
    to reload while `:last_refresh` is fresh (otherwise a re-enabled tenant is
    locked out until TTL and trips `AuthRateLimiter`). The admin UI cascade
    also disables API keys and deactivates proxy users; MCP/JSON:API only set
    the flag. In-flight connections keep running.
  - tenancy-and-auth: rate limits — manual override survives auto-resume
    (`check_auto_resume/1` skips `@manual_override_reason`), `manually_paused?`
    consulted before every check; the 1 s tick does both window reset and
    auto-resume; counters ARE persisted across restarts (`load_persisted_
    counters/1`, `save_persisted_counters/1` — but `delete_all` then insert with
    no instance column, still the open H7).
  - tenancy-and-auth: tenant deletion — blocker order = message order; routing
    rules are additionally an `ON DELETE RESTRICT` FK and the count exists to
    turn a Postgres refusal into a message; `disabled` is read fresh from the
    DB, the acting user's own membership is excluded; partition drops run
    `after_transaction` because a DROP inside the transaction holds ACCESS
    EXCLUSIVE on all ten global traffic parents until commit; a failed drop is
    an orphan and `drop_tenant_partitions/1` is idempotent; the maintenance
    worker deletes default-partition rows whose tenant no longer exists so a
    late recording retry cannot resurrect a partition; buffers are flushed
    only when there are no blockers; JSON:API 409 `tenant_has_dependents`
    carries `meta.blockers`.
  - tenancy-and-auth: licensing traps — a data-layer gate does not protect an
    `authorize?: false` caller, so `SystemController.update_tenant` strips
    non-default licensed fields at source and MCP `gate_licensed_fields/2` +
    `admin_tools.ex:1400` gate `:multi_tenant` explicitly; paper-trail WRITES
    are bypassed in `PaperTrail.VersionJsonApi` so parent updates persist on
    the free tier; `reverse_proxy` is enforced as an Ash VALIDATION (runs
    before authorization, so it holds for system actors); `advanced_retention`
    uniformity is enforced by the worker reading `http_exchanges_retention`
    for every table when unlicensed; reverse-site/certificate writes are 403
    `feature_not_licensed` and flipping `reverse_proxy_enabled` needs the
    licence. `@free_features` is `test_staleness` AND `secure_ingress`.
  - tenancy-and-auth: free mode — console reset sets `must_change_password`
    and `log_out_everywhere` revokes all sessions; `reset_admin_password/1`
    re-enables the oldest DISABLED super admin only when no enabled one
    exists; `claim_initial_setup` is race-safe (update filtered on
    `setup_pending == true`).
  - tenancy-and-auth / programmatic-surfaces: `TestController.
    verify_tenant_access` — the key's tenant must equal `:id` in the path and
    `log_viewer` keys are refused on writes; the MCP router `tools:` allowlist
    is a SECOND gate, a tool declared in `ReactiveProxy.Mcp` but absent there
    is unreachable; `SystemController.convert_atom_params` silently drops
    unlisted atom fields with a 200.
  - tls: endpoint certificate — renewal within 30 days REUSES the keypair so
    public-key pins survive while file-pinning clients must re-download;
    provisioning no-ops while an active current row exists, so
    `SECURE_INGRESS_HOSTNAMES` only reaches a fresh cert; validity 365 days;
    operator-file revalidation stamp = inode + mtime + size + mode/uid/gid per
    connection, an unstat'able file is never cached; `:ssl`'s PEM cache (~2
    min) can keep presenting the old cert after `regenerate/1`; rotation is
    per-node with no reconcile of active row vs disk
    (`endpoint_certificate_provisioner.ex:72-119`, `secure_ingress.ex:1818-1835`).
  - tls: `signature_algs` pinned to the TLS 1.3 defaults minus SHA-1 at both
    doors, `signature_algs_cert` on the ingress only (`tls_config.ex:85-152`);
    an unassigned client certificate registration authenticates as nobody
    (`:unassigned`), certificates-first ordering, deleting a proxy user leaves
    its certs unassigned; not-yet-valid upstream identities are refused at
    upload because a stored identity is immediately selectable; expiry does
    not auto-deactivate; server-certificate provenance (`:uploaded` vs
    `:tenant_ca`, 398-day and CA-remaining-lifetime caps, `tenant_ca_
    unavailable`); why there is no mTLS testssl suite (`clientAuth: optional`
    IS the 029 wire contract).
  - observability: `empty_window?/1` needs a gauge clause — a gauge is a map,
    never `== 0`, so without it every tenant writes a row per minute forever;
    the attribution rule for system-vs-tenant counters is "what the emitter
    can know" (reverse accepts and handshake refusals are system rows, a
    completed reverse handshake is the tenant's); `stream_budget_reclaimed`
    is a per-interval delta seeded from the live counter at init; the live
    Instance Health tile reads `last_instance_sample`, never a gauge; range
    percentiles return both a sample-weighted average of per-minute p95s and
    the worst minute because a true range percentile cannot be recomputed; a
    WS upgrade counts as a request (1xx), the session never does.
  - observability: `StreamBuffer` — one GenServer with per-tenant stream atoms
    inheriting config from twelve base types; `add_message/3` skips the cast
    when the buffer's mailbox exceeds 2000; full buffer flushes inline if
    ≥100 ms since the last flush, else drops oldest; no-subscriber messages
    are dropped, idle buffers reaped after 5 minutes; `StreamBuffer.fresh?/2`
    (5 s, capture-time) is applied by every high-volume producer so a backlog
    drain is recorded but not broadcast as news (`stream_buffer.ex:204-206,
    295-321, 643-702`). `messages_recording_skipped` is rendered but no
    producer feeds it.
  - observability: a total database outage cannot raise a notification about
    itself; `/up` touches no DB and `/health` still answers 503; `/health`
    reports a drained node as `UP` with `draining: true` while `/up` answers
    503 — two endpoints, two questions; `HealthCheckWorker` uniqueness period
    240 s is deliberately shorter than the 5-minute tick so consecutive runs
    are never deduped away; expiry checks are skipped and existing warnings
    retired while a feature is unlicensed, because the certificate could then
    be neither acted on nor deleted.
  - multi-instance: the health-notification flip-flop — node-local findings
    (listener, BEAM, buffers) are filed under an installation-wide reference
    by a cluster-deduplicated job, so node B's healthy tick resolves node A's
    real problem; only `metadata.node` records who observed it; the honest
    fix is per-node scheduling, not per-node references. `/up` carries no node
    identity and must never depend on the DB (a shared dependency would evict
    all N nodes). Shared `SECRET_KEY_BASE`/signing salt is the real cross-node
    requirement; cookie stickiness is for the longpoll fallback, not the
    WebSocket transport. No `SO_REUSEPORT`: instances on one host need
    distinct ports and H1 pools fragment into N pools of K.
  - boot-and-supervision: `:draining` is a SEPARATE flag from
    `:shutting_down` because the latter is read by the keep-alive loops to
    bail before the next request (right for a closing listener, wrong for a
    drain); `reset_draining_on_boot/0` exists because `:persistent_term`
    outlives an in-VM restart; the hold is clamped at 120 s because a hold
    longer than the orchestrator's grace is SIGKILLed before the drain runs.
  - testing-and-observatory: job pinning — which worker enqueues what onto
    which queue; `ScheduleWorker`'s `PullWorker` is deliberately UNPINNED and
    whoever takes it pins the rest of the chain; `INSTANCE_ID` must be stable
    across restarts or the post-restart `TestWorker` is stranded; test
    identity modes (`auto`/`ip`/`basic`/`none`), minted-per-run credentials
    held only in memory, h2c dropped in basic mode; the runner evaluates dev
    config at spawn so `DB_*` container env applies to it.
  - testing-and-observatory: conformance harness mechanism —
    `ProbeUpstream` never answers 4xx/5xx because a strict origin's 400
    scored as OUR pass on 11 cases, echoes header names byte-verbatim and
    closes when unframed; four validity gates per probe run plus a post-run
    canary; forward suites reach :8888 via `LoopbackRelay` from 127.0.0.3 with
    half-close propagated; `--add-host` uses a resolved gateway, not
    `host-gateway` (IPv6 on Docker Desktop); h2spec-forward pins
    `allowed_outbound_protocols` to `[http1]` (F14) and refuses the native
    binary on the forward door; the forward garden echo owns port 80 on its
    own bridge (`172.31.244.10`) and `/etc/hosts` must agree; garden verdict
    classifies from RAW emitted bytes because `categorize_discrepancy([], [])`
    scores a refusal and garbage as agreement; testssl-reverse mints a
    TWO-level CA and trusts only the root so a green chain proves the
    intermediate was served; ingress `-h` is off because every HTTP probe
    names the proxy itself; Autobahn's WS upstream is an in-process Bandit
    echo because `wstest echoserver` never negotiates permessage-deflate;
    autobahn-client runs as 13 per-family slices because the master report
    is written only at `/updateReports`; waivers are skip-with-reason,
    single source, narrowest suite; a transforming rule cannot be used to
    reach the echo because `rule_request_to_h1_parsed/2` rebuilds
    `headers_block` from parsed pairs (a transformed request is re-serialised,
    an untransformed one is verbatim). Harness gotcha: never run two
    `run_system_test.sh` invocations against one proxy concurrently.
  - reverse-ingress: reverse keys are materialised under
    `ssl_certs_dir/reverse` (`site_cache.ex:527`).
  - web-application: tree collapse — node stays, leaf acts on the parent's
    subtree, collapse all the way down but expand one level; direction is
    decided by `any_descendant?`, not node state; search's leaf set is
    id-keyed so path predicates cannot see it (hence `open_exchange?` and the
    explicit `close_subtree_exchanges` walk); the trailing-dot rule in
    `TreePaths`.
  - appendix: the listen backlog is clamped by `somaxconn`, so `backlog: 1024`
    is a no-op on macOS and older Linux.
- [ ] Docs kept after the 2026-09-06 audit that each carry ONE wrong section
  - `CONFORMANCE_FINDINGS.md`: the intro block, summary table and "Still open"
    section lag the finding bodies — F30 is FIXED (own bridge, 2026-08-27)
    but listed OPEN; F35/F36 have FIXED sections but no summary rows; the
    RSA+SHA1 "decision" line is closed by F34; N1/N6 rows say "Not a bug"
    while the headings say WAIVED; the forward probe line still shows N4
    unwaived (`158/1/54`, sweep table and `waivers.ex` say `158/0/55`);
    F13/F23 headings lack their "— FIXED" suffix.
  - `CONFORMANCE_TESTING.md` "Waived cases": says "six", lists four, and
    states N1, N6 and `cert_revocation` "stay failing, NOT waived" —
    `waivers.ex:128-157` has twelve entries across eight suites including
    all three. Regenerate the section from `waivers.ex`.
  - `STORAGE_CONFIGURATION.md` CA section: describes a system CA "created on
    first run … the certificate users need to install" — there is no system
    CA (`certificate_manager.ex:168-172`); `CA_SERIAL_FILE` /
    `CA_SERIAL_BACKUP_FILE` are still in config but have no consumer in
    `lib/` (dead keys — code cleanup too); omits `mcp_export_dir`; ">64KB"
    should be "> threshold, and truncated unless the domain is allowlisted".
  - `AUTO_MOCK_HEADERS.md` Prerequisites: says all operations are opt-in;
    `auto_mock_create/update/delete_enabled` all default TRUE
    (`tenant.ex:1282-1300`).
  - `STREAMING_TENANT_SETTINGS.md`: only the `body_inspect_max_bytes` section
    is true; `body_mutation_required`, `force_parse_reserialize`, the backfill
    script and the "translator strips accept-encoding" claim are all gone or
    reversed (`header_translator.ex:474` "deliberately PRESERVED").
  - `SECURE_INGRESS.md`: "Phase 2 companion agent not started" (the relay
    exists and the same doc's rpsr/1 section describes it); "No HTTP/2 on the
    proxy leg" (an H2 preface on the TLS leg IS served, only ALPN `h2` is
    absent); "daily" expiry check (every 4 h).
  - `LICENSED_FEATURES.md`: `@free_features` "(currently test_staleness)" is
    `test_staleness` and `secure_ingress`; the table omits `secure_ingress`
    and `secure_relay`; every `file:line` in the audit narrative has drifted —
    drop the line lists.
  - `DISABLING_A_TENANT.md` "Deleting versus disabling": says deletion needs
    every child row cleared by hand and leaves partitions behind — superseded
    by `Accounts.TenantDeletion` (cascade + partition drop).
  - `MCP_README.md`: `mix run create_mcp_api_key.exs` is
    `scripts/create_mcp_api_key.exs`; 20 routed tools missing from the tables
    (auth profiles, proxy client certs, upstream client certs, conformance,
    download); lists `list_observatory_targets`/`list_observatory_schedules`,
    which are defined in `mcp.ex` but NOT in the router allowlist (code
    defect). Regenerate the tables from the router list.
  - `SECURITY_AUDIT.md`: two "FIXED" rows never landed — "Certificate serial
    race: file-based locking" (serial file replaced by random 128-bit
    serials) and "Unauthenticated webhooks: IP/token rate limiting + UUID
    validation" (`webhook_controller.ex:23-98` has neither — a real open
    item). Annotate or drop the rows.
  - `UPSTREAM_MTLS.md`: "daily certificate expiry check" is `0 */4 * * *`.
  - `PROTOCOL_TESTING_GUIDE.md`: "TLS inbound (h2 via ALPN) is not covered …
    client_protocol always shows HTTP/1.1" is contradicted by its own
    `https_protocol_configs/0` (`:http2_https`, expected "HTTP/2") and by the
    recorder; also missing: `http_protocol_configs/0` drops h2c in basic mode.
  - `METRICS.md`: `get_metrics_summary/0` backs `GET /api/test/metrics/report`,
    not `/api/test/metrics`.
  - `BODY_MUTATION_DEPRECATION.md`: "Migration window" still speaks of the
    legacy path executing existing rules; References says `tenant_flags.ex`
    still computes `body_mutation_required` (it computes only
    `body_inspection_required`).
  - `MULTI_INSTANCE_DEPLOYMENT_PLAN.md`: stamp it as a dated decision record —
    "fly.toml already does LB+proxy_proto" (no `fly.toml` exists anywhere in
    history), "PubSub uses the `:pg` adapter (application.ex:107)" (no adapter
    option is set; `:pg` is merely the default), and every §1–§2 `file:line`
    anchor is stale.
  - Code defects found by the same audit, not doc issues: `editor.ex` process-
    dictionary `{__MODULE__, :local_test}` state (32 sites) regressed through
    merge 4b02452b after ff78a6a2 removed it; `mix.exs` `test.system` alias
    calls the deleted `scripts/run_integration_tests.exs`; `test_matcher.ex`
    moduledoc line 14 misstates the compiled fallback; the two unrouted
    Observatory MCP tools above — and 21 more tools declared in
    `ReactiveProxy.Mcp` but absent from the router `tools:` allowlist (same
    on `main`): `update_tenant_reverse_proxy`, the five reverse-site tools,
    the five server-certificate tools, the six export/import tools and the
    four version-history tools. `MCP_README.md` now lists only what is
    routed; adding a tool to the router means adding it there too.
- [ ] Body redaction gaps (found while documenting recording, 2026-09-05)
  - A spilled HTTP body larger than `max_decompressed_body_bytes` (32 MiB) is
    stored verbatim, unredacted: `Streaming.Recording.realize_body_if_needed/4`
    skips the recorder pipeline past the ceiling because nothing may read a
    whole large body back into memory, and there is no streaming redactor.
    Fix shape: a chunked redactor over the staged file with an overlap window
    at least as long as the longest pattern, run in the async commit task.
  - WebSocket message payloads never pass through `DataRedactor` at all
    (`WebSocketRecorder.store_payload/4`, inline and file). Routing the captured
    prefix through `redact_body/2` before storage closes the inline case.
  - Both are documented in `docs/internals/chapters/recording.adoc`
    ("Redaction and masking").
