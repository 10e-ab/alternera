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
- [x] In search/metrics view: When zooming run the search direct, and add a zoom out button
- [ ] When a user navigates to page 2, it can we a bit hidden that they are on page 2, only visible at the bottom. And the pages are not query params..
- [x] Verify that all fields are searchable in Advanced Search(Ex the new Outcome field and maybe the relation to connections) — Outcome, Outcome Phase, Outcome Reason and Direction added 2026-09-25; Connection ID already matched inbound OR outbound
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
- [x] Should we "copy" claude codes command-k: Press "Tab" for actions?
- [ ] Validate switching a certificate on a live system — swap the active cert (tenant MITM CA, reverse-proxy server certificate, secure-ingress endpoint cert, upstream client identity) on a running server and confirm new connections pick it up without a restart: cache/ETS refresh actually fires, on-disk cert/key files are rewritten, in-flight connections keep the old cert cleanly, and no handshake failures appear during the swap window.
- [ ] Manually test body transformers
- [x] Wire `allow_filter_on_masked_data` into search. Done 2026-09-26 on
  `masked-search-filter-gate` (`ReactiveProxy.Search.MaskedSearch`). Default
  stays `false` (decided): every search treats a masked value as absent.
  How the blockers that held the first cut back were resolved:
  - Live rows in the HTTP and WebSocket Messages tabs are masked with
    `MaskedSearch.mask_for_matching/2` before the in-memory match.
  - `HttpExchange.PrepareSearchFilters` (JSON:API `search`/`api_read`) is
    gated; its RESPONSES are still unmasked — that stays with the role item.
  - Regex dialect: `MaskedSearch.check_pattern_syntax/1` admits only syntax
    on which Postgres matches at least what `Regex` masks (no `\b`, `$`,
    `\S\D\W`, lazy quantifiers, lookarounds, backreferences); enforced at
    save; `MaskedSearchSyntaxTest` is a cross-engine property test.
  - Cost: raw-first predicates (`raw ILIKE p AND masked ILIKE p`). Measured
    on a 13k-exchange / 37 MB tenant-day: body search 0.6 s plain, 4.4 s
    masking every row, 0.75–2.0 s raw-first. The settings card has an info
    box on the cost; docs say it too.
  - Also closed on the way: the all-fields box and advanced `url eq` matched
    the whole URL, so a masked query-param value in the query string was
    searchable; the search timeline's URL filter matched the whole URL while
    the results matched the path.
  - MCP, same day: `search_http_proxy_logs` returned `url` with its query
    string raw (while masking `query_params` beside it), and
    `search_websocket_sessions` returned `upstream_url` raw AND its `url`
    filter matched the whole URL. Both now return URLs through
    `DataMasker.mask_url_query/2` (masked param values → mask token), and the
    sessions `url` filter matches `MaskedSearch.ash_url/2` while the switch is
    off. The MCP search filters, `get_http_exchange_body` and
    `search_websocket_messages` were already gated/masked.
- [x] Masking leftovers found while gating search (2026-09-26), all closed
  the same day:
  - Every HTTP row put the FULL URL, query string included, in HTML
    attributes (`phx-value-url`, `data-palette-scope` in
    `http_exchange_components.ex`) although the visible text drops the query
    string. Both now carry `display_url/1`; the host/domain events only read
    the host and the palette scope is a label.
  - A mask pattern saved before `check_pattern_syntax/1` existed was applied
    best-effort with only a log warning. `MaskedSearch.config/1` now raises a
    tenant `:security` notification naming it, the Data Masking card lists it
    (`MaskedSearch.pattern_problems/1`), and a Tenant `after_action` resolves
    the notification when the list is saved (which the validation only allows
    once every pattern passes).
  - A URL spelling a masked param's name percent-encoded (`tok%65n=`) was
    masked in output but not blanked by the SQL side. `MaskedSearch.ash_url/2`
    now matches each name character literally or percent-encoded.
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
    the WebSocket tab and MCP mask at display time like the HTTP tab. See the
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

### User Management & Admin
- [ ] Manually test the invite flow end-to-end (add member, receive email, set password, login)
- [x] Can we make the send email part of users a configurable option?

## Proxy/Backend

### Features
- [x] Add summary view to metrics. The idea is that we should show a summary per host/domain. Number of bytes sent/received. Number of connection. Protocols used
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
- [ ] Revisit the Metrics implementation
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

## Documentation

- [x] Remove the docs superseded by the internals guide (`docs/internals/`)
  - Done 2026-09-07 for two of the five: `COMPILED_RULE_MATCHING.md` (the
    guide's "Compiling rules and tests" section covers it; nothing but this
    list referenced it) and `GENERIC_STREAM_BUFFER_DESIGN.md` (the guide's
    "Live views and the stream buffer" section covers it; the CLAUDE.md and
    `load_test/LOAD_TEST.md` pointers now name the chapter).
  - The other three stay, because the premise above — that the guide describes
    their mechanism and nothing points at them — does not hold:
    - `BODY_MUTATION_DEPRECATION.md` is named in **user-facing error messages**
      (`rules_compiler.ex:88,93`, `transformation.ex:147`) as the migration
      guidance for a refused rule, and the interception chapter does not cover
      body mutation at all. Deleting it breaks a message shown to operators.
    - `WS_RECORDER_DROP_RETHINK.md` is cited from **27 `lib/` and `test/`
      files** as the rationale for specific mechanisms, by the section labels
      L1.1–L1.6, L2, L3, L4, "measure-first" and "audit". Reduced on
      2026-09-09 from a dated revision log to the policy statement and the
      decision record behind each label; the file name stays because of the
      citations. It agrees with the guide's recording chapter: the never-drop
      policy holds, and the L4 watermark is parked pending measurement.
    - `MULTI_INSTANCE_DEPLOYMENT_PLAN.md` carries the HAProxy/LB rollout recipe
      that `deploy/ha-example/` derives from (20 mentions here, 2 in the guide
      chapter, which covers identity and convergence rather than deployment).
      It already labels itself a dated decision record pointing at the guide.
  - Operator and reference docs stay: `METRICS.md`, `SYSTEM_NOTIFICATIONS.md`,
    `REVERSE_PROXY.md`, `MCP_README.md`, `STORAGE_CONFIGURATION.md`,
    `FREE_MODE.md`, `LICENSED_FEATURES.md`, `AUTO_MOCK_HEADERS.md`,
    `TEST_STALENESS.md`, `CONFORMANCE_FINDINGS.md`, `LIVEVIEW_PERFORMANCE.md`
    and `load_test/TUNING.md`. The guide covers their mechanism; they cover
    setup and day-to-day use.

- [x] Internals guide: verified mechanism the chapters lack (mined from the 60
  docs deleted 2026-09-06; every item was checked against `lib/` at that time)
  - PROGRESS 2026-09-07: the five `recording:` entries are folded in and the
    entries below them are struck as they land. Re-verify each against `lib/`
    before writing it — the notes are a year of drift away from the code, and
    a good half of what they claim is missing is already in the chapter in
    prose, without the identifier the note names. What went in: the
    `:persistent_term` threshold cache and the decoded-vs-wire size split
    (Bodies), a new "Reading a stored body back" section for
    `within_storage_root?/1` and the shared `date_dir/3`, a new "Timing"
    section for the three stamps, and the connection-row helpers under
    "Other recorders". Twelve chapters and roughly 36 entries remain.
  - PROGRESS 2026-09-07: streaming-path done. Of its eleven entries only four
    facts were genuinely absent; the chapter already carried StreamBudget,
    NimblePool, the sweeper, bridge controls, credit-on-ack and the refusal
    mapping. Added: a "TLS connect gate" section (the `tls_connection_sup`
    singleton it exists for, the 48 pid-keyed ETS slots and why not
    `:atomics`, and why the deadline is 20s not 4s), plus "Remembering closed
    streams" (the three RFC 9113 §5.1 verdicts and the eviction watermark)
    and "HPACK table sizes" (peer settings bound the encoder only).
  - PROGRESS 2026-09-07: inbound-lifecycle and tls done. Added a "PROXY
    protocol header" section (it is a trust boundary that cannot be defended
    in code — anyone reaching the port can forge a source address and so
    impersonate an IP-authorised proxy user; v1 only, off by default), the
    single-process passthrough loop and its ConnectionTracker refresh, a
    "Where a timeout comes from" section for the two-step precedence, and a
    "Session resumption" section in tls covering why interception disables
    tickets while the ingress runs `:stateless_with_cert` (the TCP-to-TLS
    upgrade never creates the ticket tracker) and why revocation stays
    ticket-proof. NOT written: the "43% overhead at 2000 tunnels" figure,
    which is in the note but not in the code — describe the mechanism, not
    an unverifiable measurement.
  - PROGRESS 2026-09-07: interception done. Only ONE of its five entries had
    new material. The rule-versus-test toggle asymmetry, the body-condition
    buffering through InspectionBuffer, and the staleness parent-witness rule
    with its sample thresholds are all already in the chapter, in prose. What
    went in: that an auth-profile token fetch is itself recorded
    (`AuthTokenFetcher` issues with `record_exchange: true`), so an OAuth2
    client secret or password sits in `http_exchanges` in cleartext on any
    tenant that has not configured `mask_body_patterns`, which defaults to
    empty — plus the token cache's key, skew, single-flight and negative
    caching, and why the licence check sits in `AuthHostMatcher.match/2`.
  - PROGRESS 2026-09-07: tenancy-and-auth done. Added a "Disabling a tenant"
    section (refused as an UNKNOWN subject on every surface; immediate for
    basic auth because the cache holds only the Bcrypt result and re-checks
    status on every hit, but TTL-bound for IP auth; the third outcome where a
    DB that cannot answer serves the cached entry; why re-enable RELOADS the
    IP rows rather than deleting them; in-flight connections keep running), a
    "Where a licence gate has to live" section (a policy protects nothing on
    an `authorize?: false` path, hence `strip_unlicensed_settings/1`, the
    reverse-proxy gate as a validation, retention enforced in the worker),
    and why partition drops run after the transaction. Not written: the rate
    limiter's persisted-counter detail, which the entry itself flags as the
    open H7 defect rather than settled behaviour.
  - PROGRESS 2026-09-07: multi-instance and appendix done. Added the
    health-notification flip-flop to "What is still per node" — node-local
    findings (listener, BEAM, buffers) are filed under an installation-wide
    `system:health:<key>` reference by a cluster-deduplicated job, so node B's
    healthy tick resolves node A's live problem and A's next tick raises it
    again; `HealthCheckWorker` acknowledges this in a comment and points at a
    doc for it. Added the `somaxconn` clamp to the appendix's Ports section.
  - ⚠️ ONE NOTE IS WRONG. The observability entry claims
    `messages_recording_skipped` "is rendered but no producer feeds it".
    `websocket_recorder.ex:1029` writes it with a COALESCE update. Verify
    before writing — these notes are evidence, not fact.
  - DONE 2026-09-07. Last pass: observability gained `fresh?/2` (a capture-time
    gate the producers apply, which the buffer's own staleness check cannot do
    because it measures from insert time — without it a backlog drain
    broadcasts minutes-old traffic as live) and per-tenant buffer reaping;
    boot-and-supervision gained why `:draining` and `:shutting_down` are two
    flags. testing-and-observatory, reverse-ingress and web-application needed
    nothing: pinning, the reverse key path and tree collapse are all already
    written.
  - OUTCOME: of 42 notes, roughly half described something the chapters
    already said in prose, one was wrong, and one carried a measurement that
    is nowhere in the code. The rest are folded in. Read a note as a lead to
    verify, never as text to transcribe.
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
    merge 4b02452b after ff78a6a2 removed it; `test_matcher.ex` moduledoc
    line 14 misstates the compiled fallback; the two unrouted Observatory
    MCP tools above — and 21 more tools declared in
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
  - An auth-profile token fetch records its own request body, so an OAuth2
    grant's `client_secret` or `password` sits in `http_exchanges` in
    cleartext on any tenant with default settings
    (`Testing.AuthTokenFetcher` issues with `record_exchange: true`).
    Unlike the two above this is not a gap in the redactor: the redactor is
    simply never asked. Note that `mask_body_patterns` does not mitigate it —
    for an HTTP body masking is a display filter and the stored bytes are
    untouched; only `redaction_enabled` plus `redact_body_patterns`, or
    scoping the host out, keeps it off disk. Fix shape: the internal fetch
    knows it is carrying credentials, so redact its body at the emit site
    rather than leaving it to tenant configuration. Listed in
    `docs/SECURITY_AUDIT.md` §4 as OPEN.
  - The first two are documented in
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
