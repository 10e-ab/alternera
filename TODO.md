# TODO List

## After the repo goes public
Both settings only exist for public repositories, so GitHub refuses them while
the repo is private (the fork-PR endpoint answers 422 "not allowed for private
repositories"). Do them right after the visibility flip.

- [ ] Require maintainer approval before Actions runs a fork pull request. The
  `if:` conditions in `.github/workflows/elixir.yml` already keep fork PRs off
  the self-hosted runner until the `run-ci` label is added; this setting is the
  platform-level guard behind them.
  ```bash
  gh api -X PUT repos/10e-ab/reactive_proxy/actions/permissions/fork-pr-contributor-approval -f approval_policy=all_external_contributors
  ```
- [ ] GitHub private vulnerability reporting is off by default. Enable it in
  the repo's Security settings once the repo is public, or drop that bullet
  from `SECURITY.md`.
  ```bash
  gh api -X PUT repos/10e-ab/reactive_proxy/private-vulnerability-reporting
  ```

## Web UI
- [ ] When a user navigates to page 2, it can we a bit hidden that they are on page 2, only visible at the bottom. And the pages are not query params..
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
  - ⚠️ **The test surfaces return everything unmasked** (re-surveyed
    2026-09-25). The MCP exchange tools (`proxy_tools.ex`:
    `search_http_proxy_logs`, `get_http_exchange_body`) DO apply the tenant's
    configured lists and body patterns, and `search_websocket_messages` masks
    the preview it returns. What is in the clear is a TEST's request headers
    and body: the MCP `get_test`/`list_tests` tools and the JSON:API `test`
    resource carry no `DataMasker` at all, so an API/MCP caller reads on
    those surfaces what the web editor would render as a password input.
    That is the gap this item names, and it is larger than the UI role: a
    reader token today sees strictly more of a test than a logged-in user
    does. Re-checked 2026-09-26 from the MCP side: `get_test`/`list_tests`
    (callable by a `log_viewer` key) return a mock's `response_headers` and
    `response_text_body` in the clear, and `create_test_from_exchange`
    (`test_admin`) copies a recorded response into a mock minus only
    `strip_mock_response_headers` — so a test-admin key can launder a value
    the exchange view masks: copy the exchange into a mock, read the mock.
    The web editor hides sensitive headers behind a reveal toggle but shows
    the body as stored. Masking the read side is easy; the catch is the
    round trip — a caller that edits and sends a test back would write the
    mask token into it (why the editor uses a reveal toggle). Decide this
    with the reveal role. A role/flag also has to accept that `masking_enabled` is hardcoded
    `true` in the monitor and search LiveViews — it is an assign, not a
    tenant setting, so the toggle already has its hook point.
  - Scope note: masking never affects storage. What is stored is `DataRedactor`'s
    call, made once before the exchange row is written — and, since
    2026-09-25, once per text WebSocket frame in `WebSocketRecorder`, which
    until then ran `DataMasker.mask_body/2` at write time instead (masked
    values were unrecoverable, the preview still carried them, redaction
    never applied). Both substitutions now share `ReactiveProxy.BodyPatterns`;
    the WebSocket tab and MCP mask at display time like the HTTP tab. One EMISSION policy now exists alongside them: the tenant setting
    `strip_mock_response_headers` (default `["set-cookie"]`, backfilled to
    existing tenants by `20260829122355`) names response headers never copied
    into a mock created from an exchange. Applied AT CREATION (mocks only —
    a spy never serves its stored response headers; they are the reference
    `ResponseDiffer.diff_headers/2` compares live traffic against), so the
    stored mock is what it sends and existing mocks are unaffected. Lives in the
    Tenant resource's `@testing_fields`, so it surfaces on the Testing &
    Auto-Mock settings tab, the JSON:API `/:id/testing` route, the MCP
    settings tools and export/import.
    ⚠️ `ResponseDiffer.@volatile_headers` already ignores `set-cookie`, so the
    default costs nothing in drift terms — but a tenant adding a NON-volatile
    header to the strip list gets a permanent phantom "removed" diff on every
    stripped mock.
  - `sensitive_key?/2`'s built-in patterns are **substring** matches ("auth"
    matches `X-Author`, "token" matches `X-Custom-Token`). Fine for choosing a
    password field; do not reuse them for anything destructive or for an
    authorization decision without tightening them first.

### User Management & Admin
- [ ] Manually test the invite flow end-to-end (add member, receive email, set password, login)

## Proxy/Backend

### Features
- [ ] External notification delivery (email/webhook/Slack alerts on cert expiry, rate-limit trips, cleanup failures) + user-configurable notification preferences/thresholds. Gate via Licensing (new licensed feature flag).

## Code Quality & Refactoring
- [ ] Upstream the `test_server` dispatch-timeout patch and drop the fork.
  `mix.exs` pins `johan-carlsson/test_server` at tag `v0.1.21-dispatch-timeout`:
  upstream 0.1.21 plus a 14-line change to `lib/test_server/instance.ex`
  that gives the instance's `dispatch` `GenServer.call`s a compile-time
  `:dispatch_timeout` (default 120 s) instead of the 5 s default, which a
  handler reading a multi-MB body at flow-controlled pace exceeds. Hex
  0.1.22 (2026-03) still makes the bare call, and so does upstream `main`
  (`lib/test_server/http/instance.ex`, mid-refactor with breaking renames:
  `TestServer.add/2` → `TestServer.HTTP.handle/2`, `websocket_info/2` →
  `websocket_send/2`). Open a PR against `danschultzer/test_server` adding
  the option (or `:infinity`); once it ships, move back to hex, which also
  means migrating the ~110 `TestServer.*` call sites in `test/`,
  `system_test/` and `load_test/` to the renamed API. Nothing to open
  upstream first: the two closed upstream timeout issues (#13, #39) are
  about other timeouts.
- [ ] Code defects found by the 2026-09-06 docs audit (re-checked 2026-09-26):
  - `tests_live/editor.ex` keeps `{__MODULE__, :local_test}` in the process
    dictionary; it regressed through merge 4b02452b after ff78a6a2 removed it.
  - `test_matcher.ex` moduledoc misstates the compiled fallback (it says a
    failed compiled match falls back to interpreted matching).
  - `CA_SERIAL_FILE` / `CA_SERIAL_BACKUP_FILE` (`config/config.exs`,
    `config/runtime.exs`) have no consumer in `lib/`; serials are random
    128-bit now. Dead keys.
- [ ] Can we start fresh with one migration? (The UUIDv7/rename batch it was going to umbrella is all DONE as of 2026-09-05, so this stands on its own now.)

## Maybe/Future Ideas
Ideas and features that might be worth exploring but aren't committed yet:

- [ ] Replace regex-over-diff field/element extraction in `IgnoreRuleMatcher` with a real parser per side (Jason for JSON, Saxy/SweetXml for XML) and do a structural comparison. Current approach depends on `Jason.encode!(pretty: true)` indentation conventions and a hand-rolled XML tag-stack walker over the diff text — robust enough for typical responses but brittle for unusual whitespace, deeply nested structures, or atypical XML formatting.
- [ ] Can we allow multiple actions in command-k? (Likely not worth it)
- [ ] Show in the scenario view that the verify steps is async(We also need to change back to use async verify steps)
- [ ] Should we remove "simple search" from search and add support for more "data sources" instead? For example we can have "Search HTTP", "Search WebSockets", "Search SSL Errors", "Search Passthrough Traffic" etc. Each one of them would have the same search form but different data source and maybe some different filters. Can we even support multiple data sources in the same search?
- [ ] Should we use the Action button in all tables that have "actions"?
- [ ] Can we support choosing columns to display in tables? (Per user setting)
  - If we do this we also need to change the query's for the tables to only select the columns we need to display, otherwise we are fetching a lot of data we dont need
- [ ] Implement HTTP/2 CONNECT method support (RFC 7540 Section 8.3)
  - STALE (verified 2026-08-05): the claimed in-progress branch `feature/http2-connect` no longer exists locally or on the remote, and `docs/HTTP2_CONNECT_IMPLEMENTATION_PLAN.md` is gone too. If still wanted, re-scope from scratch against the streaming codecs (H2HolderCodec), not the legacy handler the old plan targeted.

- [ ] When scaling to more pools we should create new pools asynchronously so that we don't block the main process, -- Not sure about this
- [ ] Add auto shrink/grow of pool based on max number of "ports" per tenant. 
- [ ] Add per host(per tenant) pool settings
- [ ] Should we listen to multiple ports that only allow http, https or https/2?
  - 8888 All protocols
  - 8887 https only
  - 8886 http only
  - 8885 https/2 only
- [ ] Add "Simulator" feature to /tests. The idea is to have a way to simulate traffic based on recorded exchanges. So you can replay traffic to a target system based on recorded exchanges. Or maybe we have to use use Probes
- [ ] Create rule form exchange, similar to create test from exchange
- [ ] Investigate: RFC 8441 "Bootstrapping WebSockets with HTTP/2"
- [ ] Should we support http/2 for our outbound connections in Probes and Tests?

## Recording & Storage

- [ ] **The storage caps do nothing.** `max_http_exchanges_storage_mb` and
  `max_websocket_messages_storage_mb` are editable on the Storage tab, over MCP
  and JSON:API, and exported/imported, but nothing in `lib/` reads them to
  delete anything (re-checked 2026-09-26). Either implement FIFO deletion in
  `DataCleanupWorker` when a tenant exceeds a cap, or remove the settings.

- [ ] Body redaction gaps (found while documenting recording, 2026-09-05)
  - A spilled HTTP body larger than `max_decompressed_body_bytes` (32 MiB) is
    stored verbatim, unredacted: `Streaming.Recording.realize_body_if_needed/4`
    skips the recorder pipeline past the ceiling because nothing may read a
    whole large body back into memory, and there is no streaming redactor.
    Fix shape: a chunked redactor over the staged file with an overlap window
    at least as long as the longest pattern, run in the async commit task.
  - An auth-profile token fetch records its own request body, so an OAuth2
    grant's `client_secret` or `password` sits in `http_exchanges` in
    cleartext on any tenant with default settings
    (`Testing.AuthTokenFetcher` issues with `record_exchange: true`).
    Unlike the one above this is not a gap in the redactor: the redactor is
    simply never asked. Note that `mask_body_patterns` does not mitigate it —
    for an HTTP body masking is a display filter and the stored bytes are
    untouched; only `redaction_enabled` plus `redact_body_patterns`, or
    scoping the host out, keeps it off disk. Fix shape: the internal fetch
    knows it is carrying credentials, so redact its body at the emit site
    rather than leaving it to tenant configuration. Listed in
    `docs/SECURITY_AUDIT.md` §4 as OPEN.
  - The first is documented in
    `docs/internals/chapters/recording.adoc` ("Redaction and masking"), the
    token fetch in `docs/internals/chapters/interception.adoc`.

- [ ] Verify that "Manual Cleanup" works (2026-09-09)
  - The Storage tab's **Run Cleanup Now** button
    (`storage_tab.html.heex:69-88`, `storage_tab.ex:461` `do_trigger_cleanup_job/1`)
    only enqueues an Oban job and immediately reports "Cleanup job has been
    queued and will run shortly". Nothing surfaces whether the job ever ran,
    what it deleted, or that it failed — the operator's only signal is a
    success toast for an insert. Walk it end to end against a tenant with
    expired data and confirm rows AND stored body files actually go.
  - Check the uniqueness window while doing it: the insert passes
    `unique: [period: 60]`, which overrides the worker's module-level
    `unique: [period: {50, :minutes}]` (`data_cleanup_worker.ex:28`). Confirm
    what a second click inside that window does — an `{:ok, job}` for a job
    Oban deduped away would report success while doing nothing — and that a
    manual run does not collide with, or get swallowed by, the scheduled run
    for the same tenant (the args differ by `manual_trigger`, so it should
    not, but that is untested).
  - `perform/1` reads `manual_trigger` (`data_cleanup_worker.ex:52`) — confirm
    what it changes, and whether the installation-wide passes (the system
    notification sweep) are meant to run on a per-tenant manual trigger.
  - Fix shape if the walk confirms the blind spot: report the finished job's
    outcome back to the tab rather than the insert's, and say what was
    removed.
