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
  gh api -X PUT repos/10e-ab/alternera_proxy/actions/permissions/fork-pr-contributor-approval -f approval_policy=all_external_contributors
  ```
- [ ] GitHub private vulnerability reporting is off by default. Enable it in
  the repo's Security settings once the repo is public, or drop that bullet
  from `SECURITY.md`.
  ```bash
  gh api -X PUT repos/10e-ab/alternera_proxy/private-vulnerability-reporting
  ```

## Web UI
- [ ] Give tests and traces the multi-tab modal stack Pipeline Executions
  has. Executions has a home on the Pipelines page, so it, the pipeline
  editors and the pipelines they call switch as live patches of one
  LiveView (`data-stack-home`, `PipelinesLive.Index` hosting
  `PipelineExecutionsModal`). Tests and traces still cross pages: a test
  execution or a failure review opens the tests editor, a trace's members
  open exchange details and pipeline editors, and every such move between
  two LiveViews is a full navigation that rebuilds the page. Find each
  one's home (the Tests page for test executions and the tests editor; the
  monitor for a trace and what it opens) and mount the modals there, so
  the links inside them stay patches.
- [ ] Build one shared autocomplete component and move every suggestion field onto it.
  Today there are three kinds, each with its own gaps:
  - The `SuggestInput` hook (`assets/js/hooks/suggest_input.js`): the pipeline
    editor's JSON path and name fields (`transform_editor.ex`,
    `location_picker.ex`) and the review modal's Ignore Path field. The best
    of the three: a list under the input's left edge, prefix matches first,
    arrow keys, Tab takes the top match.
  - The `VariableInput` hook (`assets/js/hooks/variable_input.js`) for
    `{{VARIABLE}}` completion, written separately.
  - Native `<datalist>` in `assertion_builder.ex`, `condition_editor.ex`,
    `replay_modal.ex`, `store_editor.ex` and `target_list.ex`. The browser
    places the popup (off to the right on a wide input, as the Ignore Path
    field showed), it cannot be styled or screenshotted, and Tab does not
    complete.
  The component should be one function component plus one hook: the list
  under the cursor's input, keyboard (arrows, Enter on a highlighted item,
  Tab takes the top match, Escape), the same filtering, dark mode, a cap on
  what is shown, and an `id`-based container LiveView leaves alone.
- [ ] The host pattern for pipelines is in a different place than the rest of the conditions. Can we unify and use the same matching we have for Tests?
- [ ] In Live - If we reach the cap to X (1000000) rows we should indicate this to the user, even when there is no filter. Because if effects the Stats Card
- [ ] Should we reduce the scan default limit in Live to 100 000?
- [ ] Should i split Connections in Live to Inbound Connection and Outbound connections. Its like this in Search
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
- [ ] Decide whether creating a mock from an exchange needs permission to see recorded values
  - A mock serves its stored response to any client whose request matches,
    so masking a mock's read does not keep its content from someone who may
    create a mock from an exchange and send a request through the proxy.
    Creating a test needs `test_admin` or `tenant_admin` on every surface,
    so a `log_viewer` cannot. A `test_admin` still can, while reading
    recorded traffic masked.
  - Background: masking applies on every surface that shows recorded data
    (`AlterneraProxy.MaskingAccess`); `tenant_admin`, or a membership/key with
    `view_unmasked` under the `:masking_access` gate, sees values unmasked
    (PR #176). Not masked, by decision: binary bodies (the patterns are
    written for text), and the values `TestsCompiler` is handed, which the
    compiled matcher compares with real requests.
- [ ] Test editor password inputs use a different rule from reads
  - The editor chooses them by `DataMasker.sensitive_key?/2` (built-in
    substring patterns plus the tenant's lists); every read applies
    `config_masked_key?/3` (the tenant's lists only). The patterns are
    substring matches ("auth" matches `X-Author`); do not reuse them for an
    authorization decision without tightening them first.

### User Management & Admin
- [ ] Manually test the invite flow end-to-end (add member, receive email, set password, login)

## Proxy/Backend
### Features
- [ ] Time matching even for exchanges that do not match anything
- [ ] External notification delivery (email/webhook/Slack alerts on cert expiry, rate-limit trips, cleanup failures) + user-configurable notification preferences/thresholds. Gate via Licensing (new licensed feature flag).
- [ ] Clustered and persistent pipeline stores, Pro features (gate via
  Licensing). Today `Pipelines.Store` is node-local ETS, empty after a
  restart: a counter counts per node, so a limit of 120 a minute let 226
  through on two nodes, and a seen-list misses a repeat that lands on the
  other node or after a restart (Alternera Store findings F23 and F6). Give
  a store a kind in `Pipelines.StoreConfig`, next to today's node-local one:
  - **Synchronized:** in memory, one value per key across the cluster. Each
    key belongs to one node (hashed over the cluster's members) and every
    operation on it runs in that node's `Store.Writer`, so increments and
    `if_absent` stay atomic. Fast, no database; entries on a node that
    stops are lost, and a membership change moves keys to new owners
    empty. For limits, counters and short-lived dedupe.
  - **Persistent:** entries in Postgres, shared by every node and kept
    through restarts, with the same per-key atomicity (increment as an
    upsert returning the count, `if_absent` as an insert that skips an
    existing key, TTL as an expiry column the sweeper clears). About a
    database round trip per operation; follows the database outage
    policy. For dedupe that must survive a restart and state worth keeping.
  Node-local stays the default, and cache containers stay node-local. The
  Store step, Lua `store.*` and the MCP tools keep one API across the three
  kinds. Update the per-node list in `multi-instance.adoc` and the Store
  guide page with it.

## Live shared editing (spec 055, phase 5 not started)
- [ ] Phase 5 (optional): broadcast draft changes on `"editing:changes"`
  across the cluster when `DNSCluster` is on; keep the poll (5 s draft,
  15 s presence) as fallback. Only matters with more than one node.
  Phases 1–4 on main (PR #302).
  - First try two real instances on one draft (never done): edits arrive,
    presence says "on another instance", a save shows Saved on the other.
  - Plan + handover: `specs/055-live-shared-editing/` (git-ignored, this
    machine only).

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
- [ ] Add support to render a diagram of a pipeline

## Recording & Storage

- [ ] Rename "the recording pipeline" (`docs/internals/chapters/recording.adoc`
  title, `images/recording-pipeline.svg`) so it is not confused with the
  user's pipelines (Pipelines, pipeline executions). Candidates: "the
  recorder", "the recording path".
