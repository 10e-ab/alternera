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
- [ ] The host pattern for pipelines is in a different place than the rest of the conditions. Can we unify and use the same matching we have for Tests?
- [ ] Ignore host/domain and "Stop Ignore host/domain" is not very user friendly. Maybe: Add host/domain to passthrough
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
    (`ReactiveProxy.MaskingAccess`); `tenant_admin`, or a membership/key with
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
- [ ] Traceability between the requests one pipeline run makes: a correlation id on every exchange the run caused, so the monitor can show them all together.
  - Today: a Request step's call records `parent_exchange_id` (one hop; `Proxy.ForwardCall`), the monitor filters on it and the exchange detail shows the parent and a call count. Missing: no id shared by a whole chain (a call whose own pipeline makes another call is only linked to its immediate parent), no link at all from an auth-profile token fetch (`InternalHttpClient`), and nothing a system behind the proxy can correlate with.
  - Standard to use: W3C Trace Context (`traceparent` / `tracestate`), a W3C Recommendation since Nov 2021 and the default propagator in OpenTelemetry. `traceparent` is `00-<trace-id 32 hex>-<parent-id 16 hex>-<flags>`. Level 2 (still a Candidate Recommendation Draft) adds the `random` flag (0x02): the right-most 7 bytes of the trace-id are random. Alternatives considered: B3 (Zipkin, legacy, kept for compatibility only), W3C Baggage (a First Public Working Draft, for key-value context, not identity), `X-Request-ID` / `X-Correlation-ID` (a convention with no spec or format; worth reading for display, not as the id).
  - Proposal, in order:
    1. A `trace_id` column on `http_exchanges` in the W3C trace-id format (16 bytes), set on the client's exchange and copied to every exchange its pipelines cause (Request step calls at any depth, auth-profile token fetches). Keep `parent_exchange_id` for the tree. Index `(tenant_id, trace_id)`. Migration via `mix ash.codegen`.
    2. If the client's request carries a valid `traceparent`, adopt its trace-id instead of minting one, so the proxy's recordings line up with the client's own traces. Requests a client sends separately but under one trace then group too.
    3. Monitor and Search: a **Trace** filter / "show related" on the exchange detail listing every exchange of the trace as a tree (parent → calls), with timings; an MCP and API field.
    4. Opt-in only, and per Request step or tenant setting: send a `traceparent` (same trace-id, a new parent-id per call) on the calls a pipeline makes. Never add or change it on the client's forwarded request by default: the proxy forwards what the client sent.
  - Open questions: what goes in the column for an exchange no pipeline touched (mint always, or only when a pipeline ran / a `traceparent` came in); whether a WebSocket session carries one; retention when the client's exchange and its calls land in different partitions.

## Live shared editing (spec 055, phase 5 not started)
- [ ] Phase 5 (optional): broadcast draft changes on `"editing:changes"`
  across the cluster when `DNSCluster` is on; keep the poll (5 s draft,
  15 s presence) as fallback. Only matters with more than one node.
  Phases 1–4 on main (PR #302).
  - First try two real instances on one draft (never done): edits arrive,
    presence says "on another instance", a save shows Saved on the other.
  - Plan + handover: `specs/055-live-shared-editing/` in worktree
    `bandit-http2-cve-b709ef`.

## Assistant sidebar (spec 057, not started)
- [ ] Pick up the in-app assistant sidebar: a super admin of a local
  installation chats, from any page, with the coding agent installed and
  signed in on the same machine; the agent gets the proxy's MCP tools
  through a key minted per conversation and edits pipeline drafts through
  the 055 phase 3 lease tools.
  - Everything is written, nothing is built: `specs/057-assistant-sidebar/`
    (git-ignored, this machine only) holds DISCUSSION, ANALYSIS, DECISIONS
    (D1–D4, C1–C6), spec, plan, research (R1–R12), data-model, four
    contracts, quickstart and `tasks.md` (T001–T046). Read DECISIONS.md
    first, then tasks.md.
  - Decided: the proxy spawns the agent's CLI once per turn
    (`claude -p --output-format stream-json --resume <id>`), no model key
    in the proxy; permission prompts go to an MCP tool the proxy serves and
    show as cards; per-tenant `assistant_data_access`
    (config_only / masked / unmasked, default config_only); per-user working
    folder, empty = no file tools; super admins only; 30-day retention.
  - First task is T001, a spike on the dev box: the permission tool's
    input/return shape is undocumented and the CLI aborts an idle HTTP tool
    call after 5 min unless `CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT` is raised in
    the spawned env.
  - Depends on 055 phase 3 (lease clients, branch
    `055-live-shared-editing-phase2`) for the two draft-editing tasks
    (T035/T036); everything else can proceed. The spec branch
    `057-assistant-sidebar` sits in worktree `infallible-euclid-6b0888` at
    055 phase 2 with no commits of its own.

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
- [ ] Investigate making a pipeline's parameters explicit. A nested pipeline
  counts on variables other pipelines set, by name: the shared health
  pipeline (`reactive-api · health`) reads `vars.health` from the inner
  API pipeline and `vars.timestamp` from the outer one, and nothing but
  its scripts says so. The editor's "Reads variables" line and the
  preview's Inputs block show the contract; they do not declare it.
  - Declared inputs and outputs per pipeline (names, maybe types), checked
    when the pipelines are saved or compiled, so a missing or renamed
    variable is caught before traffic finds it.
  - All pipelines of an exchange share one variable namespace, so one
    pipeline can overwrite another's variable without meaning to. Not
    known to be a real problem yet, but worth making explicit: scoping,
    a warning when two pipelines write the same name, or a declared
    owner per variable.
  - Spec 056 S4 (Call with inputs and a result) gives called pipelines
    explicit inputs; see whether the same declaration fits nested ones.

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
- [ ] Rename "the recording pipeline" (`docs/internals/chapters/recording.adoc`
  title, `images/recording-pipeline.svg`) so it is not confused with the
  user's pipelines (Pipelines, pipeline executions). Candidates: "the
  recorder", "the recording path".
