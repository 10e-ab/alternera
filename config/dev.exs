import Config
config :ash, policies: [show_policy_breakdowns?: true]

# Configure ignored hosts for passthrough (no SSL interception or recording)
config :reactive_proxy,
  ignored_hosts: [
    # Example hosts that should be passed through without interception
    # "example.com",
    # "api.internal.com"
  ],
  # Enable TLS debug logging in development
  tls: [
    log_level: :debug,
    log_alert: true
  ],
  # Proxy server configuration (client -> proxy)
  proxy: [
    port: 8888,
    accept_workers: 10
  ],
  # Inbound timeouts (client -> proxy)
  inbound: [
    # How long to wait for client to send first bytes of request
    initial_request_timeout_ms: 30_000,
    # How long to wait for client to send all headers
    headers_timeout_ms: 10_000,
    # How long to wait for client to send full request body
    body_timeout_ms: 60_000,
    # How long before closing an idle client connection
    idle_timeout_ms: 600_000,
    # How long before closing an idle CONNECT tunnel
    tunnel_idle_timeout_ms: 600_000,
    # HTTP/2 max concurrent streams per connection (RFC 7540 recommends >= 100, NGINX default is 128)
    http2_max_concurrent_streams: 128
  ],
  # Outbound settings (proxy -> upstream/backend servers)
  outbound: [
    # HTTP/1.1 specific
    # Number of connections per tenant/host
    http1_pool_size: 10,
    # Timeout to acquire a connection from the pool
    http1_pool_timeout_ms: 5_000,
    # How long before closing an idle connection
    http1_idle_timeout_ms: 10_000,
    # HTTP/2 specific
    # Fallback max concurrent streams (used if server doesn't advertise in SETTINGS)
    http2_max_concurrent_streams_fallback: 100,
    # Max HTTP/2 connections per host (grown on demand)
    http2_max_connections_per_host: 10,
    # Threshold (0.0-1.0) at which a connection is considered "busy" (triggers new connection creation)
    # Lower = more aggressive connection creation, higher = more stream reuse
    http2_busy_threshold: 0.8,
    # Timeout (ms) for waiting in HTTP/2 queue when all connections are busy
    # Set to 0 to disable queuing and fall back to HTTP/1.1 immediately
    http2_queue_timeout_ms: 5_000,
    # Shared
    # How long to wait for upstream server to respond
    response_timeout_ms: 30_000
  ],
  # Adaptive bulk insert buffering for high-throughput scenarios
  exchange_buffer_enabled: true,
  exchange_buffer: [
    # Switch to bulk mode when insert rate exceeds this (requests/sec)
    buffer_threshold: 50,
    # Switch back to single inserts when rate drops below this
    cooldown_threshold: 30,
    # Flush buffer every N milliseconds
    flush_interval: 100,
    # Max records to insert in single batch
    flush_batch_size: 100,
    # Sliding window for rate calculation (seconds)
    rate_window: 5
  ]

# Configure your database
config :reactive_proxy, ReactiveProxy.Repo,
  username: System.get_env("DB_USER") || "postgres",
  password: System.get_env("DB_PASSWORD") || "postgres",
  hostname: System.get_env("DB_HOST") || "localhost",
  database: System.get_env("DB_NAME") || "reactive_proxy_dev",
  port: String.to_integer(System.get_env("DB_PORT") || "5432"),
  stacktrace: true,
  show_sensitive_data_on_connection_error: true,
  pool_size: 10

# TrafficRepo for high-throughput traffic inserts (synchronous_commit=off)
config :reactive_proxy, ReactiveProxy.TrafficRepo,
  username: System.get_env("DB_USER") || "postgres",
  password: System.get_env("DB_PASSWORD") || "postgres",
  hostname: System.get_env("DB_HOST") || "localhost",
  database: System.get_env("DB_NAME") || "reactive_proxy_dev",
  port: String.to_integer(System.get_env("DB_PORT") || "5432"),
  stacktrace: true,
  show_sensitive_data_on_connection_error: true,
  pool_size: 10

# ObanRepo for background jobs (keeps Oban queries out of app metrics)
config :reactive_proxy, ReactiveProxy.ObanRepo,
  username: System.get_env("DB_USER") || "postgres",
  password: System.get_env("DB_PASSWORD") || "postgres",
  hostname: System.get_env("DB_HOST") || "localhost",
  database: System.get_env("DB_NAME") || "reactive_proxy_dev",
  port: String.to_integer(System.get_env("DB_PORT") || "5432"),
  log: false,
  pool_size: 1

# For development, we disable any cache and enable
# debugging and code reloading.
#
# The watchers configuration can be used to run external
# watchers to your application. For example, we can use it
# to bundle .js and .css sources.
config :reactive_proxy, ReactiveProxyWeb.Endpoint,
  # Binding to all interfaces to allow Docker access
  http: [ip: {0, 0, 0, 0}, port: String.to_integer(System.get_env("PORT") || "4000")],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  secret_key_base: "iZEGapmlBLJ5KLn2+CdDJHEHD2FVpG5bhOW4df4AW/0pyY1b3n2skfNApaXaO+oM",
  watchers: [
    esbuild: {Esbuild, :install_and_run, [:reactive_proxy, ~w(--sourcemap=inline --watch)]},
    tailwind: {Tailwind, :install_and_run, [:reactive_proxy, ~w(--watch)]}
  ]

# ## SSL Support
#
# In order to use HTTPS in development, a self-signed
# certificate can be generated by running the following
# Mix task:
#
#     mix phx.gen.cert
#
# Run `mix help phx.gen.cert` for more information.
#
# The `http:` config above can be replaced with:
#
#     https: [
#       port: 4001,
#       cipher_suite: :strong,
#       keyfile: "priv/cert/selfsigned_key.pem",
#       certfile: "priv/cert/selfsigned.pem"
#     ],
#
# If desired, both `http:` and `https:` keys can be
# configured to run both http and https servers on
# different ports.

# Watch static and templates for browser reloading.
config :reactive_proxy, ReactiveProxyWeb.Endpoint,
  live_reload: [
    web_console_logger: true,
    patterns: [
      ~r"priv/static/(?!uploads/).*(js|css|png|jpeg|jpg|gif|svg)$",
      ~r"priv/gettext/.*(po)$",
      ~r"lib/reactive_proxy_web/(?:controllers|live|components|router)/?.*\.(ex|heex)$"
    ]
  ]

# Enable dev routes for dashboard and mailbox
config :reactive_proxy, dev_routes: true, token_signing_secret: "vcq3Jj0JV0F6TbPqgqZle69vgj/Dh3NO"

# Configure logger
# File handlers with rotation are configured in application.ex using Erlang's :logger_std_h
config :logger,
  level: :info

# Disable debug.log file handler for performance testing
config :reactive_proxy, :log_rotation, debug: [enabled: false]

# Console configuration
config :logger, :console,
  format: "$metadata[$level] $message\n",
  metadata: [:request_id, :con_id, :ten_id]

# Set a higher stacktrace during development. Avoid configuring such
# in production as building large stacktraces may be expensive.
config :phoenix, :stacktrace_depth, 20

# Initialize plugs at runtime for faster development compilation
config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  # Include debug annotations and locations in rendered markup.
  # Changing this configuration will require mix clean and a full recompile.
  debug_heex_annotations: true,
  debug_attributes: true,
  # Enable helpful, but potentially expensive runtime checks
  enable_expensive_runtime_checks: true

# Disable swoosh api client as it is only required for production adapters.
config :swoosh, :api_client, false
