# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :mime,
  extensions: %{"json" => "application/vnd.api+json"},
  types: %{"application/vnd.api+json" => ["json"]}

config :ash_json_api,
  show_public_calculations_when_loaded?: false,
  authorize_update_destroy_with_error?: true

config :ash,
  allow_forbidden_field_for_relationships_by_default?: true,
  include_embedded_source_by_default?: false,
  show_keysets_for_all_actions?: false,
  default_page_type: :keyset,
  policies: [no_filter_static_forbidden_reads?: false],
  keep_read_action_loads_when_loading?: false,
  default_actions_require_atomic?: true,
  read_action_after_action_hooks_in_order?: true,
  bulk_actions_default_to_errors?: true,
  # Count string length in codepoints, matching how the SQL data layer counts,
  # so max_length bounds what is actually stored. The alternative, :mixed,
  # counts graphemes in Elixir and defers to the data layer for atomic updates;
  # a grapheme holds unboundedly many combining characters, so under :mixed a
  # max_length constraint does not bound a value's size at all. That is the
  # advisory ash 3.33.0 fixes: EEF-CVE-2026-82752, also CVE-2026-82752 and
  # GHSA-cwjv-574p-59f6, https://osv.dev/vulnerability/EEF-CVE-2026-82752 —
  # affects ash through 3.32.3. Individual attributes can override the default
  # with the :length_count constraint.
  default_string_length_count: :codepoints

config :spark,
  formatter: [
    remove_parens?: true,
    "Ash.Resource": [
      section_order: [
        :admin,
        :authentication,
        :tokens,
        :postgres,
        :json_api,
        :resource,
        :code_interface,
        :actions,
        :policies,
        :pub_sub,
        :preparations,
        :changes,
        :validations,
        :multitenancy,
        :attributes,
        :relationships,
        :calculations,
        :aggregates,
        :identities
      ]
    ],
    "Ash.Domain": [
      section_order: [
        :admin,
        :json_api,
        :resources,
        :policies,
        :authorization,
        :domain,
        :execution
      ]
    ]
  ]

config :alternera,
  # Whether this installation may hold a licence at all. `true` shows the
  # licence-key form, the admin panel's License tab and the gated parts of
  # the user guide; a verified key then turns features on. `false` is the
  # Free edition: no key form, the gated sections of the guide hidden, and
  # a key already stored in the database ignored. A release sets it with
  # ALTERNERA_PRO=true (config/runtime.exs), in dev as well; test sets it.
  pro_edition: false,
  # Licensed through configuration, without a key: every feature on. Only
  # dev.exs and test.exs set it; no environment variable does, and it needs
  # `pro_edition` to count.
  pro: false,
  ecto_repos: [Alternera.Repo],
  generators: [timestamp_type: :utc_datetime],
  # Test mode enables /api/test/* endpoints for remote system testing.
  #
  # When false (default): all /api/test/* endpoints return 403 Forbidden.
  # When true: endpoints are accessible but still require API key auth.
  #
  # SECURITY: This flag MUST remain false in production. It allows API key
  # holders to reconfigure tenant settings, toggle metrics, and query exchanges.
  # Only enable it temporarily when running system tests against a remote server.
  #
  # See TestController for the full list of endpoints exposed.
  test_mode_enabled: false,
  # Allowlist for the SSRF guard: hosts that may be loopback or private.
  # An entry is `host[:port][@forward|@reverse|@both]` and answers for the
  # reverse door (a site's upstream) alone unless it says otherwise
  # (`Alternera.SsrfAllowlist`). dev/test allow loopback at both doors
  # for their TestServer instances.
  ssrf_connect_allowlist: [],
  # Operator dashboards (LiveDashboard, Oban Web). Routes are always compiled
  # and require an is_super_admin user; these runtime flags control whether
  # they respond at all (404 when off). Overridden per environment via the
  # LIVE_DASHBOARD_ENABLED / OBAN_DASHBOARD_ENABLED env vars in runtime.exs.
  live_dashboard_enabled: false,
  oban_dashboard_enabled: false,
  # Feature flags for experimental/optional features
  # When disabled: tabs hidden, buttons hidden, schedulers don't run
  features: %{
    probes_enabled: false,
    scenarios_enabled: false,
    observatory_enabled: false
  },
  ash_domains: [
    Alternera.Accounts,
    Alternera.Proxy,
    Alternera.Mcp,
    Alternera.SSL,
    Alternera.Pipelines,
    Alternera.Monitoring,
    Alternera.Search,
    Alternera.Testing,
    Alternera.Telemetry,
    Alternera.Observatory,
    Alternera.Editing,
    Alternera.Assistant,
    Alternera.Landscape,
    Alternera.Intakes,
    Alternera.Conversations,
    Alternera.Work,
    Alternera.Alerts,
    Alternera.Specs
  ],
  # Note: the legacy `streaming_h1_via_pool` and `streaming_h2_via_holder`
  # levers were removed in 024 — `H1PoolForwarder` is the sole H1 forwarding
  # path and `H2HolderCodec` + `H2ConnectionHolder` the sole H2 path; both
  # flags had zero readers in `lib/`.
  # Show LiveView process memory in the navbar (useful for debugging)
  show_navbar_memory: false,
  # Delay before allowing LiveView hibernation when tab becomes hidden (milliseconds)
  # Prevents rapid hibernate/wake cycles when user quickly switches tabs
  # Set to 0 for immediate hibernation
  liveview_hibernate_delay_ms: 5_000,
  # Storage paths - can be overridden in runtime.exs or environment variables
  storage_paths: [
    # Directory for storing SSL certificates
    ssl_certs_dir: "priv/ssl/certs",
    # CA certificate file
    ca_cert_file: "priv/ssl/ca-cert.pem",
    # Directory for storing large request/response bodies
    body_storage_dir: "priv/body_storage",
    # Root for MCP `save_to_file` exports. Client-supplied export paths are
    # resolved inside this directory; absolute paths and `..` are rejected.
    mcp_export_dir: "priv/mcp_exports",
    # The assistant's coding agent (spec 057): its empty working folder when
    # the user set none, and each turn's prompt file.
    assistant_dir: "priv/assistant"
  ],
  # Eager (async) H1 pool worker dials: DISABLED. NimblePool's async-init
  # path (`{ref, result}` completions + demonitor-flush in the pool under
  # burst) triggered reproducible beam.smp segfaults in ERTS msgq
  # receive-marker code — 21 node-killing crashes across OTP 27.3.4.14,
  # 28.3.1 and 28.5.0.3 (2026-07-09/10); zero crashes and 100% success on
  # every load tier after disabling. The TLS connect gate (see
  # H1Connection) keeps the inline fallback dials fast, so lazy init costs
  # nothing measurable. Do NOT flip to true without several full-tier
  # `https2_https1` load runs + `dmesg | grep segfault` checks.
  h1_eager_dial: false,
  # Proxy configuration defaults
  # These are the single source of truth for all proxy settings.
  # Runtime config (runtime.exs) only overrides when env vars are explicitly set.
  # Per-tenant settings (via UI) override these when configured.
  proxy_defaults: [
    # Proxy server (client -> proxy)
    # NOTE: port, accept_workers, backlog, and max_connections are config-file-only —
    # no env var overrides are provided. Changing them requires a redeploy.
    port: 8888,
    accept_workers: 10,
    # TCP listen backlog — how many connections queue in the kernel before acceptance
    backlog: 1024,
    # Hard cap on simultaneous proxy connections (new connections rejected above this)
    max_connections: 5000,

    # Graceful shutdown drain budget in SECONDS. Controls how long
    # `HttpProxyServer.terminate/2` waits for in-flight connections to finish
    # before force-killing them. The HttpProxyServer child_spec adds 3s of
    # buffer on top of this for phase-3 socket nudges, phase-5 force-kill,
    # late-registration polling, logging, and telemetry.
    #
    # Tune based on your longest expected in-flight request:
    #   - Short API traffic: 5-10s is plenty
    #   - Large uploads/downloads: 30-120s
    #   - Long-polling / SSE: as long as the longest acceptable in-flight hold
    #
    # IMPORTANT: your container orchestrator's graceful-stop window
    # (Docker `stopGracePeriod`, Kubernetes `terminationGracePeriodSeconds`)
    # must be >= this value + 5s or the orchestrator will SIGKILL the VM
    # mid-drain and none of the graceful shutdown runs.
    #
    # Runtime override: ALTERNERA_SHUTDOWN_DRAIN_SECONDS env var.
    shutdown_drain_seconds: 10,

    # Connection admission control (overload protection)
    # Limits concurrent connections in handshake phase to prevent CPU exhaustion.
    #
    # What a token covers differs per door. On the forward port (8888) it is
    # held from accept until the connection's first bytes are classified
    # (HttpProxyServer.handle_connection/3) and is released BEFORE the TLS leg's
    # handshake — SecureIngress.tls_accept/3 runs without one. Only the reverse
    # TLS listener holds it through a TLS handshake (ReverseProxy.Listener).
    #
    # Raised 500 -> 1000 after measuring the secure forward-proxy ingress (029):
    # at 1000 concurrent connections the old 500 refused 14-50% of them (worst
    # right after a restart) while admitting all of them cost nothing
    # measurable — warm runs at 500 and 1000 were within run-to-run noise on
    # both throughput and latency. So the cap has to exceed the number of
    # connections that can be established at once, not the number of
    # handshakes in flight.
    #
    # One pool for both doors, shared fairly when full: an address below its
    # fair share reclaims the biggest holder's oldest pending connection, so a
    # single address (a load generator) still gets all of it, but one flooding
    # the pool with silent connections cannot lock everyone else out.
    # See docs/SECURE_INGRESS.md "Capacity: concurrent handshakes".
    #
    # Runtime override: ALTERNERA_MAX_PENDING_HANDSHAKES env var.
    max_pending_handshakes: 1_000,
    # Total connection limit across all tenants
    max_total_connections: 5_000,

    # Inbound timeouts (client -> proxy) in milliseconds
    inbound_initial_request_timeout_ms: 30_000,
    inbound_headers_timeout_ms: 10_000,
    inbound_body_timeout_ms: 60_000,
    inbound_tunnel_idle_timeout_ms: 600_000,
    # Bound on ONE blocking write to a client, for every inbound door (H1
    # forwarder, H2 codec, CONNECT establishment). A client that stops reading
    # its TCP socket blocks the writer; without this the listeners' `:infinity`
    # applied, and the writer sat there holding an upstream pool worker until
    # the 300 s stale sweep killed it. Paired with `send_timeout_close`
    # everywhere it is used, because after a send timeout the number of bytes
    # actually written is unknown and the socket must not be reused.
    inbound_send_timeout_ms: 30_000,
    inbound_http2_max_concurrent_streams: 128,

    # Outbound HTTP/1.1 (proxy -> upstream). The streaming pool's worker count
    # per upstream key is `H1ConnectionPool.default_size/0` (16), overridden
    # per tenant by `streaming_h1_pool_size`; there is no global knob for it.
    # Pool checkout timeout: how long a caller waits to acquire a pooled connection.
    # 30s handles HTTP/2→HTTP/1 fan-out where many multiplexed streams compete
    # for a limited pool of HTTP/1.1 connections to the same upstream.
    # Tunable at runtime via ALTERNERA_OUTBOUND_HTTP1_POOL_TIMEOUT_MS env var.
    outbound_http1_pool_timeout_ms: 30_000,
    outbound_http1_idle_timeout_ms: 10_000,

    # Outbound HTTP/2 (proxy -> upstream)
    # Fallback for servers that don't advertise MAX_CONCURRENT_STREAMS
    #
    # NOTE: This fallback is rarely used in normal operation:
    # - When server doesn't send MAX_CONCURRENT_STREAMS → proxy uses :infinity (unlimited)
    # - When server sends a limit → proxy uses that value
    # - This fallback only applies if state.max_streams is somehow nil (shouldn't happen)
    #
    # RFC 7540: If MAX_CONCURRENT_STREAMS is not advertised, there is no limit.
    # The proxy correctly interprets nil as :infinity per the spec.
    outbound_http2_max_concurrent_streams_fallback: 100,
    # H2 holder selection (per upstream key): the connection cap, and the
    # share of a connection's advertised MAX_CONCURRENT_STREAMS at which the
    # proxy opens another one. Tenants override both.
    outbound_http2_max_connections_per_host: 20,
    outbound_http2_busy_threshold: 0.8,
    # At the cap with every connection full: serve over HTTP/1.1 (true) or
    # refuse the stream (false). Tenants override.
    outbound_http2_fallback_to_http1: true,
    # Idle close for an upstream HTTP/2 connection with no open stream.
    # Matches H2ConnectionHolder's own default; tenants override.
    outbound_http2_idle_timeout_ms: 30_000,

    # Shared outbound read timeout - timeout between receiving data chunks
    # 60s aligns with NGINX proxy_read_timeout / Apache ProxyTimeout defaults
    outbound_read_timeout_ms: 60_000,

    # Inbound request-body rate floor (bytes/sec), Apache mod_reqtimeout MinRate-style:
    # while the proxy is waiting on the client, body progress extends the read deadline
    # by bytes/rate seconds (capped at one read_timeout_ms window) instead of resetting
    # it, so a one-byte drip inside every idle window cannot hold an upstream pool worker
    # forever (R.U.D.Y.). 500 B/s is a 4 kbit/s link. 0 disables the floor.
    inbound_body_min_rate_bytes_per_sec: 500,

    # Per-tenant HTTP/2 stream budget (AIMD adaptive limiting)
    # Total concurrent streams allowed across all connections for one tenant.
    # stream_budget_initial: starting budget on first burst for a tenant. AIMD recovers up to
    # this value after a decrease. Should cover normal peak traffic so RST_STREAM only fires
    # under real overload. With max_concurrent_streams_fallback=100, the division cap only
    # reduces per-connection SETTINGS below 100 when connections > budget/100.
    stream_budget_initial: 10_000,
    stream_budget_min: 100,
    # Minimum streams per connection (never starve a connection)
    stream_budget_min_per_connection: 2,
    # Additive increase step per tick
    stream_budget_increase_step: 50,
    # AIMD tick interval in milliseconds
    stream_budget_tick_ms: 2_000,

    # Bytes of request and response bodies held in memory for pipelines' body
    # steps, summed over the instance (`Proxy.HeldBytesBudget`). A hold past it
    # is not taken: the body goes through untouched. nil: a quarter of the
    # system's memory at boot. 0 turns the budget off.
    held_memory_budget_bytes: nil,

    # How long a pipeline step's claim on that budget waits for room, in a
    # line (`Proxy.HeldBytesBudget`), before the step fails as `memory_limit` (503 with
    # Retry-After for a request, 502 for a response), and how many claims
    # may wait at once; one more fails at once (`Pipelines.BodyClaim`). A
    # step waits at most half its own time. 0 waits not at all.
    held_memory_claim_wait_ms: 10_000,
    held_memory_claim_queue_max: 100,

    # The most bytes one body a pipeline holds may take, on disk past the
    # spool threshold (`Proxy.HeldDiskBudget.body_max_bytes/0`). A body over
    # it is refused (413 for a request, 502 for a response) whatever the
    # pipeline's `over_limit`, and what was spooled of it is dropped. A
    # pipeline's `body_max_bytes` of 0 means up to it.
    held_body_max_bytes: 1_073_741_824,

    # Bytes of held bodies on disk, summed over the instance
    # (`Proxy.HeldDiskBudget`). nil: half the free space of the body storage
    # directory at boot. 0 turns the budget off.
    held_disk_budget_bytes: nil,

    # Security hardening (pre-authentication protection)
    # Per-IP connection limit before authentication (prevents single-IP flood).
    #
    # MUST stay well below `max_total_connections` or this limiter is dead code:
    # the node check refuses at `total >= max_total_connections` while this one
    # refuses at `new_count > max_connections_per_ip`, so an equal value means
    # the node cap always fires first and a single IP can consume every slot
    # (~1 byte per socket, pre-auth) before this limit is ever consulted.
    # There is no loopback or trusted-peer exemption: the count is keyed on the
    # raw peer address, so every client behind one NAT, one fronting load
    # balancer, or one CI host shares a single budget — as does the proxy's own
    # loopback traffic (InternalHttpClient probes and token fetches). 1000 is
    # chosen against that shared-egress case rather than against a single
    # browser, and still leaves 5 such origins under the 5000 node cap. Raise it
    # for a deployment that fronts many clients behind one address.
    # The stream_budget AIMD mechanism provides per-tenant backpressure above
    # this layer.
    # Override via ALTERNERA_MAX_CONNECTIONS_PER_IP env var.
    max_connections_per_ip: 1_000,
    # Maximum number of headers per request (Apache default: 100)
    max_header_count: 100,
    # Maximum size of a single header value in bytes (8KB)
    max_header_size_bytes: 8192,
    # Failed authentication rate limiting
    failed_auth_max_attempts: 10,
    failed_auth_block_duration_ms: 60_000,
    # How often expired auth blocks are cleaned up (ms)
    failed_auth_cleanup_interval_ms: 60_000,

    # Maximum result set size that allows sorting by non-PK fields on the Search page.
    # A column sort is offered only when the matching set is known to hold at most
    # this many rows: by the timeline's count, by a scan that reached the end of the
    # range, or because the tenant has no more rows than this in the time range (a
    # boundary lookup this many rows down the id index). Otherwise only the
    # timestamp sort is allowed (uses PK index).
    sort_row_threshold: 100_000,

    # Body storage thresholds (shared across BodyStorage, StreamingBodyCollector,
    # WebSocketRecorder, and HttpProxyServer streaming threshold)
    # Bodies smaller than inline_threshold are stored in the DB; larger go to disk.
    body_inline_threshold_bytes: 65_536,
    # Maximum body size to store (request or response). Larger bodies are truncated.
    body_max_size_bytes: 104_857_600,

    # WebSocket storage limits
    websocket_max_body_size_bytes: 104_857_600,
    # NOTE: Config-file-only — no env var override. Changing requires a redeploy.
    websocket_max_in_memory_sessions: 10_000,

    # NOTE: Config-file-only — no env var override. Changing requires a redeploy.
    # Bytes included in body preview for real-time monitoring.
    # Full body is loaded on demand when a row is expanded.
    body_preview_size: 1024
  ],
  # Cache TTLs - how long various caches hold data before refreshing
  # Lower values = fresher data but more DB/compute load
  # Higher values = less load but staler data
  cache_ttls: [
    # Credential/tenant lookup cache (Authenticator)
    auth_cache_ttl_ms: 300_000,
    # API key validation cache (CachedApiKeyAuth plug)
    api_key_cache_ttl_ms: 60_000,
    # Reverse-site sign-in by a client's API key (Proxy.ApiKeySignIn):
    # how long another node keeps signing in a key that was revoked
    client_api_key_cache_ttl_ms: 30_000,
    # Trusted issuers' key sets (Proxy.JwksCache): how long a fetched set is
    # used before it is fetched again
    client_jwks_cache_ttl_ms: 600_000,
    # How long after its last successful fetch a key set stays in use while
    # fetching it again fails; past that its tokens are refused
    client_jwks_max_stale_ms: 3_600_000,
    # Settings cache refresh interval (SettingsCache GenServer)
    settings_refresh_ms: 300_000,
    # LiveView tenant membership cache (LiveUserAuth)
    tenant_membership_cache_ttl_ms: 300_000
  ],
  # Every recording buffer: a row that keeps failing with a transient error
  # for longer than this is quarantined (loudly) on its next failure instead
  # of being retried forever. See Alternera.Proxy.RecordingRetry.
  recording_retry: [
    max_age_ms: 10 * 60 * 1_000,
    # Ladder a direct (unbuffered) writer sleeps through before giving up on a
    # transient failure, one entry per retry. See RecordingRetry.
    direct_backoffs_ms: [50, 150, 400, 1000]
  ],
  # Route HTTP exchange recording through the ExchangeBuffer: batched inserts,
  # and rows park in crash-surviving ETS until they are durable. Off falls back
  # to one retrying insert per exchange from the recording task (weaker, and
  # what the test suite uses so writes stay on the test's sandbox connection).
  exchange_buffer_enabled: true,
  # Exchange buffer - batches HTTP exchange inserts to reduce DB round-trips
  # The batch size is the most one insert takes, not what it waits for: in
  # light traffic a batch is what has arrived since the last tick.
  # EXCHANGE_BUFFER_BATCH_SIZE sets it without a rebuild.
  exchange_buffer: [
    flush_interval_ms: 100,
    flush_batch_size: 500
  ],
  # Connection rows through the ConnectionBuffer: opens and closes batched.
  # Off writes each from a process of its own (the test suite).
  connection_buffer_enabled: true,
  connection_buffer: [
    flush_interval_ms: 100,
    flush_batch_size: 500,
    flush_concurrency: 4
  ],
  # Pipeline executions through Pipelines.ExecutionBuffer: batched inserts
  # across exchanges, parked in crash-surviving ETS until durable. Off writes
  # each exchange's executions from a task of their own (the test suite).
  pipeline_execution_buffer_enabled: true,
  pipeline_execution_buffer: [
    flush_interval_ms: 100,
    flush_batch_size: 100,
    flush_concurrency: 4
  ],
  # WebSocket message buffer - batches WS message inserts
  websocket_message_buffer: [
    flush_interval_ms: 50,
    flush_batch_size: 200
  ],
  # WebSocket session buffer - batches WS session updates. The only buffer that
  # still switches between direct and bulk inserts by rate, so it is the only
  # one that reads buffer_threshold/cooldown_threshold/rate_window_s; the two
  # above always batch and ignored those keys.
  websocket_session_buffer: [
    buffer_threshold: 100,
    flush_interval_ms: 50,
    flush_batch_size: 50,
    rate_window_s: 5,
    cooldown_threshold: 50
  ],
  # Monitoring & cleanup intervals
  monitoring: [
    # Socket/port monitor
    socket_check_interval_ms: 30_000,
    socket_warning_threshold: 500,
    socket_critical_threshold: 1_000,
    # Consecutive samples that must ALL exceed the critical threshold before it
    # is reported as a leak — a busy proxy spikes and drains, a leak does not.
    socket_sustained_samples: 20,
    # Whether a sustained port-leak also raises an operator notification.
    # Disabled in test: the monitor ticks for the whole suite and its writes
    # would land outside the ExUnit sandbox.
    socket_monitor_notifications: true,
    # Connection tracker idle reaping
    connection_idle_timeout_s: 300,
    # Passthrough stats collection
    stats_flush_interval_ms: 60_000,
    stats_cleanup_interval_ms: 300_000,
    # Stats aggregation retention
    stats_minute_retention_hours: 24,
    stats_hourly_retention_days: 7,
    stats_daily_retention_days: 30,
    # WebSocket session cleanup
    websocket_cleanup_interval_ms: 3_600_000,
    websocket_stale_minutes: 5,
    # Connection cleanup
    connection_cleanup_interval_ms: 3_600_000
  ],
  # Pool internal tuning - rarely changed, but available for production tuning
  pool_internals: [
    # Pool recreation drain (PoolManager): how long retired pools may stay
    # busy before they are terminated, and how often idle ones are collected
    drain_timeout_ms: 30_000,
    drain_poll_interval_ms: 100,
    # Memory pressure check interval
    memory_pressure_poll_ms: 5_000,
    # Whether memory pressure lowers the held-bytes budget's limit in force
    # (`Proxy.MemoryPressure`)
    memory_pressure_budget: true
  ],
  # TLS configuration
  tls: [
    # Log level for SSL/TLS operations (:debug, :info, :warning, :error)
    # Use :warning or :error in production to avoid leaking handshake details
    log_level: :warning,
    # Whether to log TLS alerts
    log_alert: false
  ],
  # HTTP/2 flow control configuration (Cowboy-inspired)
  # See Alternera.Proxy.FlowControl.Config for documentation
  http2_flow_control: %{
    # WINDOW_UPDATE thresholds (bytes) - only acknowledge when pending bytes exceed threshold
    # MUST be <= initial window size (64KB) to avoid deadlock
    # 32KB gives good batching while staying well under the limit
    connection_window_update_threshold_bytes: 32_768,
    # 32KB
    stream_window_update_threshold_bytes: 32_768,

    # Buffer limits (bytes) - stop acknowledging when exceeded to apply upstream backpressure
    # 16MB - total across all streams
    max_connection_buffer_size_bytes: 16_000_000,
    # 8MB - per stream
    max_stream_buffer_size_bytes: 8_000_000,

    # Writer byte-based watermarks (replaces message-count watermarks)
    # 512KB - signal pool to pause
    writer_high_watermark_bytes: 524_288,
    # 64KB - signal pool to resume
    writer_low_watermark_bytes: 65_536,

    # Write batching (bytes) - accumulate DATA frames before flushing to reduce syscalls
    # 64KB
    write_batch_threshold_bytes: 65_536
  },
  # StreamBuffer configuration for high-frequency LiveView updates
  # Batches messages to prevent LiveView mailbox overflow under load
  stream_buffer: %{
    # Global enable/disable flag
    enabled: true,
    # Per-stream configuration
    streams: %{
      # HTTP exchanges (requests/responses) - highest volume stream
      http_exchanges: %{
        enabled: true,
        batch_interval: 100,
        max_buffer_size: 100,
        max_message_age: 5
      },
      # WebSocket messages - high volume stream
      websocket_messages: %{
        enabled: true,
        batch_interval: 100,
        max_buffer_size: 100,
        max_message_age: 5
      },
      # SSL certificate errors - low volume stream
      certificate_errors: %{
        enabled: true,
        batch_interval: 200,
        max_buffer_size: 100,
        max_message_age: 10
      },
      # Pipeline executions - low volume stream
      pipeline_executions: %{
        enabled: true,
        batch_interval: 200,
        max_buffer_size: 100,
        max_message_age: 10
      },
      # Test (mock/spy) executions - low volume stream
      test_executions: %{
        enabled: true,
        batch_interval: 200,
        max_buffer_size: 100,
        max_message_age: 10
      },
      # Passthrough statistics - low volume periodic updates
      passthrough_stats: %{
        enabled: true,
        batch_interval: 1000,
        max_buffer_size: 100,
        max_message_age: 30
      },
      # Rate limit statistics - low volume periodic updates
      rate_limit_stats: %{
        enabled: true,
        batch_interval: 500,
        max_buffer_size: 100,
        max_message_age: 10
      }
    }
  },
  # Default settings for new tenants
  # These values can be used to pre-populate settings or reset to defaults
  default_settings: %{
    # Response headers never copied into a mock built from a recorded exchange.
    # `Set-Cookie` by default: a mock serving a recorded one hands a captured
    # session identifier to whoever hits it. A tenant deliberately mocking a
    # login endpoint can remove it.
    strip_mock_response_headers: ["set-cookie"],
    # Masking - hide sensitive data in UI but keep in database
    mask_headers: [
      "authorization",
      "cookie",
      "set-cookie",
      "x-api-key",
      "x-auth-token",
      "api-key",
      "access-token",
      "authentication",
      "proxy-authorization",
      "client-secret",
      "client_secret"
    ],
    mask_query_params: [
      "token",
      "api_key",
      "apikey",
      "password",
      "secret",
      "access_token",
      "accesstoken",
      "refresh_token",
      "auth",
      "session_id",
      "sid",
      "client_secret",
      "client-secret"
    ],
    # Each pattern is prefixed with the `(?i)` inline flag so the KEY name matches
    # case-insensitively (`Password=`, `Access_Token`) — an upstream using
    # non-conforming casing would otherwise silently bypass masking. The value
    # char classes (`[^"]*`, `[^&\s]+`) are case-agnostic already, so this only
    # broadens key matching.
    mask_body_patterns: [
      # JSON password patterns
      ~s/(?i)"password"\\s*:\\s*"[^"]*"/,
      ~s/(?i)"secret"\\s*:\\s*"[^"]*"/,
      ~s/(?i)"token"\\s*:\\s*"[^"]*"/,
      ~s/(?i)"api_key"\\s*:\\s*"[^"]*"/,
      ~s/(?i)"apiKey"\\s*:\\s*"[^"]*"/,
      # OAuth/OIDC credential fields, JSON bodies (token-endpoint responses).
      # NOTE: the "token" pattern above requires a leading quote, so it does NOT
      # cover "access_token"/"refresh_token" — they need their own.
      ~s/(?i)"client_secret"\\s*:\\s*"[^"]*"/,
      ~s/(?i)"access_token"\\s*:\\s*"[^"]*"/,
      ~s/(?i)"refresh_token"\\s*:\\s*"[^"]*"/,
      ~s/(?i)"id_token"\\s*:\\s*"[^"]*"/,
      # OAuth/login credential fields, form-encoded bodies (token requests,
      # login forms)
      ~s/(?i)client_secret=[^&\\s]+/,
      ~s/(?i)access_token=[^&\\s]+/,
      ~s/(?i)refresh_token=[^&\\s]+/,
      ~s/(?i)id_token=[^&\\s]+/,
      ~s/(?i)password=[^&\\s]+/
    ],
    # Redaction - permanently remove sensitive data before storage
    redact_headers: [],
    redact_query_params: [],
    redact_body_patterns: [],
    # Network settings
    # Hosts with certificate pinning that should bypass SSL interception.
    # A bare entry matches only that host; each has its `*.` twin so the
    # hosts below it are ignored too (the twins the 044 data migration gave
    # existing tenants).
    ignored_hosts: [
      # Microsoft Authentication & Office 365
      "login.microsoftonline.com",
      "*.login.microsoftonline.com",
      "login.live.com",
      "*.login.live.com",
      "msauth.net",
      "*.msauth.net",
      "msftauth.net",
      "*.msftauth.net",
      "microsoftazuread-sso.com",
      "*.microsoftazuread-sso.com",
      # Apple Services
      "appleid.apple.com",
      "*.appleid.apple.com",
      "gsa.apple.com",
      "*.gsa.apple.com",
      "itunes.apple.com",
      "*.itunes.apple.com",
      # Google Services
      "accounts.google.com",
      "*.accounts.google.com",
      "oauth2.googleapis.com",
      "*.oauth2.googleapis.com",
      "googleapis.com",
      "*.googleapis.com",
      # WebAuthn Testing
      "webauthn.io",
      "*.webauthn.io"
    ],
    ssl_skip_verification_hostnames: [],
    # Recording settings
    recording_mode: :record_all,
    # Protocol settings
    outbound_protocol_preference: :http1
    # Note: Retention settings now use *_retention attributes with defaults
    # from Defaults module functions, not from config. See Defaults.retention_default() etc.
  }

# OTP SSL session cache limits.
# Uncomment and tune to bound :tls_connection_sup memory growth over long uptimes.
# config :ssl,
#   session_lifetime: 86400,
#   session_cache_client_max: 1000,
#   session_cache_server_max: 1000

# Reverse-proxy ingress (feature 026). Off by default: with enabled: false the
# reverse listener supervisor is never started and no reverse ports are open,
# regardless of tenant configuration.
# Runtime overrides: ALTERNERA_REVERSE_PROXY_ENABLED / ALTERNERA_REVERSE_PROXY_TLS_PORT /
# ALTERNERA_REVERSE_PROXY_HTTP_PORT / ALTERNERA_REVERSE_PROXY_ACCEPT_WORKERS /
# ALTERNERA_REVERSE_PROXY_SESSION_RESUMPTION ("true"|"false") /
# ALTERNERA_REVERSE_PROXY_PROXY_PROTOCOL ("true"|"false").
#
# `session_resumption` enables TLS 1.3 stateless session tickets on the TLS
# listener, for sites that ask for no client certificate; see
# Proxy.SecureIngress.SessionTickets ("The reverse door").
#
# `proxy_protocol` reads the client's address from a PROXY protocol v1 header
# on both listeners. Whoever can reach the ports can then claim any address:
# only for ports that a load balancer alone can reach. The forward port has a
# setting of its own (`:proxy_protocol_enabled`).
config :alternera, :reverse_proxy,
  enabled: false,
  tls_port: 8443,
  http_port: 8080,
  accept_workers: 4,
  session_resumption: true,
  proxy_protocol: false

# Secure forward-proxy ingress (feature 029): TLS + mTLS acceptance on the
# shared proxy port. With certfile/keyfile unset, TLS connection attempts are
# refused (logged) and plain traffic is unaffected. plaintext: :deny refuses
# unencrypted proxy connections on the shared port (cloud hardening).
# Licensed via the :secure_ingress feature (Licensing).
# Runtime overrides: SECURE_INGRESS_PLAINTEXT ("allow"|"deny") /
# SECURE_INGRESS_CERTFILE / SECURE_INGRESS_KEYFILE / SECURE_INGRESS_HOSTNAMES
# (comma-separated) / SECURE_INGRESS_SESSION_RESUMPTION ("true"|"false").
#
# `session_resumption` enables TLS 1.3 stateless session tickets on the TLS
# leg (client certificate retained across resumption — auth is unaffected);
# see Proxy.SecureIngress.SessionTickets.
#
# `hostnames` and `provision_endpoint_cert` govern
# Alternera.SSL.EndpointCertificateProvisioner's boot-time, in-app
# generation of the endpoint TLS identity — used only when certfile/keyfile
# are NOT configured (env-provisioned certs always win).
config :alternera, :secure_ingress,
  plaintext: :allow,
  certfile: nil,
  keyfile: nil,
  hostnames: ["localhost"],
  provision_endpoint_cert: true,
  session_resumption: true

# OTP's TLS 1.3 server mints 3 session tickets per completed handshake by
# default — inline before the handshake reply, serialized through the single
# per-listener ticket tracker, each embedding the full client leaf DER. One
# is enough here: anti-replay is off, so clients may reuse a ticket, and
# every resumed handshake mints a fresh one anyway. NOTE this is `:ssl` app
# env (read per handshake by tls_server_connection_1_3), not :alternera
# — node-wide, but only ticket-enabled listeners are affected and the secure
# ingress is the only one that enables tickets.
config :ssl, server_session_tickets_amount: 1

# The web endpoint, as the core reads it (`Alternera.EndpointConfig`):
# named here so no module under lib/alternera/ references the web layer.
config :alternera, :web_endpoint, AlterneraWeb.Endpoint

# The user guide's implementation, as the core reads it (`Alternera.UserGuide`).
config :alternera, :user_guide, AlterneraWeb.UserDocs

# Who links a pipeline save to the task it was saved for
# (`Pipelines.Changes.LinkToTask`): named here because Pipelines sits
# below Work and may not refer to it.
config :alternera, :pipeline_saved, Alternera.Work.PipelineChanges

# What the plugin SDK asks of the pipelines (`Alternera.Plugin.Host`).
config :alternera_plugin_sdk, :host, Alternera.Plugins.PluginHost

# What a resource package's policies and changes ask of the proxy
# (`Alternera.Resource.Host`, spec 069).
config :alternera_resource_sdk, :host, Alternera.Resources.Host
# A resource package's own UI reads and writes records the Resources page's way.
config :alternera_resource_ui, :host, Alternera.Resources.UIHost

# Who else is in a step's settings, on a plugin editor's Configuration line
# (`Alternera.Plugin.Editor.section_toggle/1`).
config :alternera_plugin_editor, :presence, AlterneraWeb.PipelinesLive.Editor.StepFields

# The condition rows and picker a plugin editor draws
# (`Alternera.Plugin.Editor.Conditions`).
config :alternera_plugin_editor, :conditions, AlterneraWeb.Components.ConditionEditor

# What the policy checks ask about an actor's roles (`Alternera.Checks.ActorRoles`),
# named here so the checks do not depend on the Accounts resources at compile time.
config :alternera, :actor_roles, Alternera.Accounts.EffectiveRole

# What the SSL notifiers do after their action commits (`Alternera.SSL.Notifiers.Effects`),
# named here so the SSL resources do not depend on the proxy at compile time.
config :alternera, :ssl_notifier_effects, Alternera.Application.SSLNotifierEffects

# Usage plans (`Alternera.Proxy.ClientLimits`): how often each node moves its quota
# counts into `client_quota_usage` and reads every node's totals back, and how long the
# rows of an ended window are kept.
config :alternera, :client_limits,
  client_limits_flush_ms: 5_000,
  client_quota_retention_days: 90

# What every client does (`Alternera.Proxy.ClientUse`): how often each node moves its
# counts into `client_use_minutes`, `client_refusals` and `client_unknown_keys`, how long
# their rows are kept, and how many unknown-key rows a tenant keeps a day.
config :alternera, :client_use,
  flush_ms: 60_000,
  minutes_retention_days: 31,
  refusals_retention_days: 90,
  unknown_keys_per_day: 1_000

# What `Accounts` and `SettingsCache` ask of the parts above them
# (`Alternera.Accounts.Hooks`, `Alternera.SettingsCache.Hooks`), named here so
# the Kernel references none of them.
config :alternera, :accounts_hooks, Alternera.Application.AccountsHooks
config :alternera, :settings_cache_hooks, Alternera.Application.SettingsCacheHooks

# What `Pipelines` asks of `Testing`, and `Testing` of `Workers`, each of which sits above it
# (`Alternera.Pipelines.Hooks`, `Alternera.Testing.Hooks`).
config :alternera, :pipelines_hooks, Alternera.Application.PipelinesHooks
config :alternera, :testing_hooks, Alternera.Application.TestingHooks

# What `ExportImport` asks of `Mcp`, which sits above it (`Alternera.ExportImport.Hooks`):
# a recipe's import runs its check.
config :alternera, :export_import_hooks, Alternera.Application.ExportImportHooks

# The Throttle and Circuit breaker gates the containers reach (`Alternera.Pipelines.Guards`),
# one per kind, from the shipped alternera_plugin_throttle and
# alternera_plugin_circuit_breaker packages; checked at boot.
config :alternera, :guards, %{
  throttle: Alternera.Plugins.Throttle.Gate,
  circuit_breaker: Alternera.Plugins.CircuitBreaker.Gate
}

# What intercepts the proxy's traffic (`Alternera.Proxy.Interceptors`): the proxy
# owns the hooks and names neither implementation.
config :alternera, :proxy_interceptors,
  pipelines: Alternera.Pipelines.ProxyHook,
  tests: Alternera.Testing.ProxyHook,
  simulations: Alternera.Testing.Simulator.ProxyHook

# Configures the endpoint
config :alternera, AlterneraWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: AlterneraWeb.ErrorHTML, json: AlterneraWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Alternera.PubSub,
  # NOTE: In production, this is overridden by LIVE_VIEW_SIGNING_SALT env var in runtime.exs
  live_view: [signing_salt: "CRkBk+h4"]

# Configures the mailer.
#
# This "Local" adapter is the compile-time fallback only — Alternera.Email
# (the only place outbound mail is actually sent from) overrides the adapter
# per call with an SMTP config built from the installation's stored email
# settings (Admin → Email, Alternera.SystemSettings; there is no
# environment-variable configuration). This line is effectively unused
# outside of `config :alternera, :email_delivery, :configured_mailer`
# (config/test.exs), which is what lets the test suite's
# Swoosh.Adapters.Test adapter receive mail.
config :alternera, Alternera.Mailer, adapter: Swoosh.Adapters.Local

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  alternera: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ],
  # The user guide's diagram renderer (mermaid) as an ESM entry with code
  # splitting: docs.js is the small core and each diagram type is a chunk
  # fetched on demand, so a docs page loads only what it draws.
  # `scripts/check_docs_bundle_size.sh` guards the gzip budget.
  docs: [
    args:
      ~w(js/docs.js --bundle --format=esm --splitting --target=es2022 --outdir=../priv/static/assets/js/docs),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ],
  # The Script step's Lua editor (CodeMirror 6, ~120 KB gzipped) as its own
  # script, so app.js does not carry it: the LuaEditor hook injects
  # lua_editor.js the first time a Script step's editor mounts.
  lua_editor: [
    args: ~w(js/lua_editor.js --bundle --target=es2022 --outdir=../priv/static/assets/js),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ],
  # The API definition's Docs tab: Swagger UI (swagger-ui-dist, ~1.7 MB)
  # as its own script and style sheet (api_docs.js, api_docs.css), which
  # the ApiDocs hook injects the first time a Docs tab opens.
  api_docs: [
    args: ~w(js/api_docs.js --bundle --target=es2022 --outdir=../priv/static/assets/js),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ],
  # The JSON:API's own Swagger UI page (/api/json/swaggerui): the pinned
  # swagger-ui-dist files copied as they are, so the page loads nothing from
  # a CDN. Its "Try it out" runs as the signed-in user, so a script swapped
  # on a third-party host would act as them.
  swagger_ui: [
    args:
      ~w(node_modules/swagger-ui-dist/swagger-ui-bundle.js node_modules/swagger-ui-dist/swagger-ui-standalone-preset.js node_modules/swagger-ui-dist/swagger-ui.css --outdir=../priv/static/assets/swagger-ui),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ],
  # The Lua editor's Format button: StyLua (WebAssembly, ~870 KB gzipped)
  # in a Web Worker, fetched only when Format is first pressed. The .wasm is
  # emitted beside the bundle under a content-hashed name. A worker so the
  # pages' CSP needs no 'wasm-unsafe-eval' (see the worker's comment).
  lua_format_worker: [
    args:
      ~w(js/lua_format_worker.js --bundle --target=es2022 --loader:.wasm=file --asset-names=[name]-[hash] --public-path=/assets/js --outdir=../priv/static/assets/js),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ],
  # The JavaScript step's Format button: a JavaScript formatter (plain JS,
  # ~130 KB gzipped) in a Web Worker, fetched only when Format is first
  # pressed on such a step.
  js_format_worker: [
    args: ~w(js/js_format_worker.js --bundle --target=es2022 --outdir=../priv/static/assets/js),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.2.4",
  alternera: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    # Lets Tailwind resolve the `phoenix-colocated` import that app.css pulls in
    # for Phoenix.LiveView.ColocatedCSS. Mirrors the :esbuild config above.
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configures Elixir's Logger with Erlang :logger_std_h handlers for file rotation
# Log rotation is built into OTP's logger handlers (since OTP 21)
config :logger,
  # Use local timezone instead of UTC
  utc_log: false,
  # Compile-time purge level - messages below this are removed at compile time
  compile_time_purge_matching: [
    [level_lower_than: :debug]
  ]

config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id, :con_id, :ten_id, :exch_id, :trace_id]

# Log rotation configuration
# These values can be overridden via environment variables in runtime.exs
config :alternera, :log_rotation,
  # Enable/disable log rotation (if false, logs grow indefinitely)
  enabled: true,
  # Log directory (relative or absolute path)
  log_dir: "logs",
  # Debug log configuration
  debug: [
    filename: "debug.log",
    # 50 MB max file size before rotation
    max_no_bytes: 50 * 1024 * 1024,
    # Keep 3 rotated files (debug.log.0, debug.log.1, debug.log.2)
    max_no_files: 3,
    # Compress rotated files
    compress_on_rotate: true
  ],
  # Info log configuration
  info: [
    filename: "alternera.log",
    # 50 MB max file size before rotation
    max_no_bytes: 50 * 1024 * 1024,
    # Keep 5 rotated files
    max_no_files: 5,
    # Compress rotated files
    compress_on_rotate: true
  ],
  # Error log configuration
  error: [
    filename: "error.log",
    # 10 MB max file size before rotation
    max_no_bytes: 10 * 1024 * 1024,
    # Keep 10 rotated files (errors are important to keep longer)
    max_no_files: 10,
    # Compress rotated files
    compress_on_rotate: true
  ]

# Elixir's built-in JSON for Phoenix (controllers, sockets, LiveView, the
# body parser) and for the json/jsonb columns (`Alternera.PostgrexTypes`).
# Jason stays a dependency: the code that needs its options (pretty printing,
# ordered objects) calls it directly, and so do Req and Ash.
config :phoenix, :json_library, JSON

for repo <- [
      Alternera.Repo,
      Alternera.TrafficRepo,
      Alternera.SearchRepo,
      Alternera.ObanRepo
    ] do
  config :alternera, repo, types: Alternera.PostgrexTypes
end

# Parameters the request logger replaces with [FILTERED]. "token" covers the
# one-time sign-in token posted to the token exchange and the password-reset
# token; matching is by substring, so "_csrf_token" is filtered too.
config :phoenix, :filter_parameters, ["password", "token", "secret"]

# Configure Content-Security-Policy headers to protect against XSS attacks
# LiveView requires websockets (connect-src), inline scripts (unsafe-inline), and eval (unsafe-eval)
# For production, consider using nonces instead of 'unsafe-inline' and 'unsafe-eval'
config :phoenix, :put_secure_browser_headers, %{
  "content-security-policy" =>
    "default-src 'self'; " <>
      "script-src 'self' 'unsafe-inline' 'unsafe-eval'; " <>
      "style-src 'self' 'unsafe-inline'; " <>
      "img-src 'self' data: https:; " <>
      "font-src 'self' data:; " <>
      "connect-src 'self' ws: wss:; " <>
      "frame-ancestors 'none'; " <>
      "base-uri 'self'; " <>
      "form-action 'self'"
}

# Configure timezone database
config :elixir, :time_zone_database, Tz.TimeZoneDatabase

# Disable Oban.Met auto-start so we can supervise it ourselves with tuned
# options (reporter check_interval raised from the 1s default to 5s to cut
# idle CPU from the job-counter loop).
config :oban_met, auto_start: false

# Configure Oban for background job processing.
#
# NOTE: the Cron plugin (and its full crontab) is configured in
# config/runtime.exs — NOT here — so the test-staleness schedule can be
# overridden at boot via TEST_STALENESS_CRON in releases (compile-time cron
# env vars never worked in releases; see the Observatory 027 migration note).
config :alternera, Oban,
  repo: Alternera.ObanRepo,
  plugins: [
    {Oban.Met, reporter: [check_interval: :timer.seconds(5)]},
    {Oban.Plugins.Pruner, max_age: 60 * 24 * 3600}
  ],
  queues: [
    maintenance: 1,
    probes: 5,
    scenarios: 3,
    # Scheduled pipeline tests (spec 067): in-process, a run per schedule.
    pipeline_tests: 2,
    # Releases written to an environment's git branch (`Pipelines.EnvironmentGit`).
    git: 2,
    observatory: 1,
    # Schedule tick/dispatch must never queue behind a job on :observatory
    # (concurrency 1: the pull and the stuck-run cleanup; a test run and its
    # restart are on the per-instance queue, `Observatory.instance_queue/0`) —
    # a delayed tick misses its minute and silently skips exact-minute schedules
    observatory_scheduler: 1
  ]

# What else must hold before a release goes live (`Pipelines.ActivationGuards`):
# a release built against a request version that waits for a decider's yes
# is not made live.
config :alternera, :release_guards, [Alternera.Intakes.ReleaseGate]

# What goes live together with a pipeline (`Pipelines.GoesLive`): the alert
# rules changed in a request's draft.
config :alternera, :goes_live, [Alternera.Alerts.DraftRules]

# The plugins this installation builds with (docs/WRITING_PLUGINS.md): a
# plain data file, `%{deps: [...], plugins: [...], resource_domains: [...]}`,
# which mix.exs reads for `deps` and `mix alternera.plugin` writes. Imported
# as well as read, so that Mix tracks it and recompiles when it changes;
# importing a file that holds only a map configures nothing.
plugins_file = Path.expand("plugins.exs", __DIR__)

if File.exists?(plugins_file) do
  import_config("plugins.exs")

  case Code.eval_file(plugins_file) do
    {%{} = plugin_list, _binding} ->
      for key <- [:plugins, :resource_domains], Map.has_key?(plugin_list, key) do
        config :alternera, key, List.wrap(Map.fetch!(plugin_list, key))
      end

    {other, _binding} ->
      raise "config/plugins.exs must hold a map, got: #{inspect(other)}"
  end
end

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
