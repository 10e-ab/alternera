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
- [ ] Licensed per-member and per-key "view unmasked" flag, and `allow_filter_on_masked_data` behind the same gate
  - Done 2026-09-27: masking applies on every surface that shows recorded
    data (monitor, search, body preview and download, JSON:API, MCP, test
    reads over the API) and is lifted for whoever acts as `tenant_admin`
    there (`ReactiveProxy.MaskingAccess`, on `Accounts.EffectiveRole`). In
    the web application a permitted viewer still sees masked values until
    they press **Show masked values**.
  - Left, as agreed: an orthogonal boolean on the membership and on the API
    key (a key's capped by its creator's), editable where roles are, that
    lets a role below `tenant_admin` see recorded values.
    `MaskingAccess.unmasked?/2` is the one function that changes. One new
    licensing feature gates the flag and `allow_filter_on_masked_data`;
    without it a stored `allow_filter_on_masked_data` is ignored and every
    search matches stored values (read it through an `effective_` function,
    as `Tenant.effective_partition_interval/1` does), since the one user
    of such an installation is its admin.
  - Not masked, by decision: binary bodies (the patterns are written for
    text), and the values `TestsCompiler` is handed, which the compiled
    matcher compares with real requests.
  - A mock serves its stored response to any client whose request matches,
    so masking a mock's read does not keep its content from someone who may
    create a mock from an exchange (`test_admin`; over the JSON:API any
    member, `Test`'s create policy is `actor_present()`) and send a request
    through the proxy. Closing it means deciding who may create a mock from
    an exchange.
  - The test editor still chooses its password inputs by
    `DataMasker.sensitive_key?/2` (built-in substring patterns plus the
    tenant's lists), a different rule from the one every read applies
    (`config_masked_key?/3`, the tenant's lists only). The patterns are
    substring matches ("auth" matches `X-Author`); do not reuse them for an
    authorization decision without tightening them first.
- [ ] Remove the `Tenant`-struct actor bypasses (`RoutingRule`, `HttpExchange`, `Test`, `TestExecution`, `Scenario`, `TestCompilationStatus`, `RuleExecution`): nothing authenticates as a `Tenant`, so they never match.
- [ ] Decide whether creating a test should need `test_admin` for signed-in members: `Test`'s create policy is `actor_present()`, so a `log_viewer` may create one in the web application and over the JSON:API; the MCP tool needs `test_admin`.

### User Management & Admin
- [ ] Manually test the invite flow end-to-end (add member, receive email, set password, login)

## Proxy/Backend
- [x] Add authenticated user match condition to Rule and Tests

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

- [ ] Body redaction gaps (found while documenting recording, 2026-09-05)
  - A spilled HTTP body larger than `max_decompressed_body_bytes` (32 MiB) is
    stored verbatim, unredacted: `Streaming.Recording.realize_body_if_needed/4`
    skips the recorder pipeline past the ceiling because nothing may read a
    whole large body back into memory, and there is no streaming redactor.
    Fix shape: a chunked redactor over the staged file with an overlap window
    at least as long as the longest pattern, run in the async commit task.
  - Documented in `docs/internals/chapters/recording.adoc` ("Redaction and
    masking").
