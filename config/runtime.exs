import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/reactive_proxy start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :reactive_proxy, ReactiveProxyWeb.Endpoint, server: true
end

# Cloak encryption vault configuration
# CLOAK_KEY is optional in dev/test (will use a default key)
# In production, CLOAK_KEY must be set to a Base64-encoded 32-byte key
# Generate with: 32 |> :crypto.strong_rand_bytes() |> Base.encode64()
config :reactive_proxy, ReactiveProxy.Vault,
  ciphers: [
    default: {
      Cloak.Ciphers.AES.GCM,
      tag: "AES.GCM.V1",
      key:
        Base.decode64!(
          System.get_env("CLOAK_KEY") || Base.encode64(:crypto.strong_rand_bytes(32))
        ),
      iv_length: 12
    }
  ]

# Storage path configuration from environment variables
# These override the defaults set in config.exs
storage_paths = [
  ssl_certs_dir:
    System.get_env("SSL_CERTS_DIR") ||
      Application.get_env(:reactive_proxy, :storage_paths)[:ssl_certs_dir],
  ca_cert_file:
    System.get_env("CA_CERT_FILE") ||
      Application.get_env(:reactive_proxy, :storage_paths)[:ca_cert_file],
  ca_serial_file:
    System.get_env("CA_SERIAL_FILE") ||
      Application.get_env(:reactive_proxy, :storage_paths)[:ca_serial_file],
  ca_serial_backup_file:
    System.get_env("CA_SERIAL_BACKUP_FILE") ||
      Application.get_env(:reactive_proxy, :storage_paths)[:ca_serial_backup_file],
  body_storage_dir:
    System.get_env("BODY_STORAGE_DIR") ||
      Application.get_env(:reactive_proxy, :storage_paths)[:body_storage_dir]
]

config :reactive_proxy, storage_paths: storage_paths

# PROXY protocol configuration
# Set PROXY_PROTOCOL_ENABLED=true to enable PROXY protocol v1 header parsing
# This is typically needed when running behind a load balancer like Fly.io's proxy
config :reactive_proxy,
  proxy_protocol_enabled: System.get_env("PROXY_PROTOCOL_ENABLED") == "true"

# Feature flags from environment variables
# These override the compile-time defaults in dev.exs/prod.exs
feature_overrides =
  [
    if(env = System.get_env("OBSERVATORY_ENABLED"),
      do: {:observatory_enabled, env == "true"}
    ),
    if(env = System.get_env("PROBES_ENABLED"),
      do: {:probes_enabled, env == "true"}
    ),
    if(env = System.get_env("SCENARIOS_ENABLED"),
      do: {:scenarios_enabled, env == "true"}
    )
  ]
  |> Enum.reject(&is_nil/1)
  |> Map.new()

if feature_overrides != %{} do
  existing = Application.get_env(:reactive_proxy, :features, %{})
  config :reactive_proxy, features: Map.merge(existing, feature_overrides)
end

# Test mode exposes test API endpoints (/api/test/*)
# Override compile-time default at runtime via environment variable
if env = System.get_env("TEST_MODE_ENABLED") do
  config :reactive_proxy, test_mode_enabled: env == "true"
end

# Performance metrics collection (pool stats, timing, queue pressure)
# Set PERFORMANCE_METRICS_ENABLED=false to disable and reduce CPU usage
# Default: true (enabled for backward compatibility)
if env = System.get_env("PERFORMANCE_METRICS_ENABLED") do
  config :reactive_proxy, performance_metrics_enabled: env != "false"
end

# Proxy server configuration (client -> proxy)
# Only set when environment variables are explicitly provided.
# Defaults are in config.exs under :proxy_defaults.
#
# Environment variables:
# REACTIVE_PROXY_PORT: The port the proxy listens on
# REACTIVE_PROXY_ACCEPT_WORKERS: Number of concurrent accept workers
# REACTIVE_PROXY_MAX_PENDING_HANDSHAKES: Max concurrent connections in handshake phase
# REACTIVE_PROXY_MAX_TOTAL_CONNECTIONS: Max total connections across all tenants
proxy_overrides =
  [
    if(env = System.get_env("REACTIVE_PROXY_PORT"), do: {:port, String.to_integer(env)}),
    if(env = System.get_env("REACTIVE_PROXY_ACCEPT_WORKERS"),
      do: {:accept_workers, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_MAX_PENDING_HANDSHAKES"),
      do: {:max_pending_handshakes, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_MAX_TOTAL_CONNECTIONS"),
      do: {:max_total_connections, String.to_integer(env)}
    ),
    # Security hardening settings
    if(env = System.get_env("REACTIVE_PROXY_MAX_CONNECTIONS_PER_IP"),
      do: {:max_connections_per_ip, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_MAX_HEADER_COUNT"),
      do: {:max_header_count, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_MAX_HEADER_SIZE_BYTES"),
      do: {:max_header_size_bytes, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_FAILED_AUTH_MAX_ATTEMPTS"),
      do: {:failed_auth_max_attempts, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_FAILED_AUTH_BLOCK_DURATION_MS"),
      do: {:failed_auth_block_duration_ms, String.to_integer(env)}
    )
  ]
  |> Enum.reject(&is_nil/1)

if proxy_overrides != [], do: config(:reactive_proxy, :proxy, proxy_overrides)

# Inbound timeouts (client -> proxy) in milliseconds
# Only set when environment variables are explicitly provided.
#
# Environment variables:
# REACTIVE_PROXY_INBOUND_INITIAL_REQUEST_TIMEOUT_MS: Wait for client to send first bytes
# REACTIVE_PROXY_INBOUND_HEADERS_TIMEOUT_MS: Wait for client to send all headers
# REACTIVE_PROXY_INBOUND_BODY_TIMEOUT_MS: Wait for client to send full body
# REACTIVE_PROXY_INBOUND_IDLE_TIMEOUT_MS: Idle connection timeout
# REACTIVE_PROXY_INBOUND_TUNNEL_IDLE_TIMEOUT_MS: CONNECT tunnel idle timeout
# REACTIVE_PROXY_INBOUND_HTTP2_MAX_CONCURRENT_STREAMS: HTTP/2 max concurrent streams
inbound_overrides =
  [
    if(env = System.get_env("REACTIVE_PROXY_INBOUND_INITIAL_REQUEST_TIMEOUT_MS"),
      do: {:initial_request_timeout_ms, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_INBOUND_HEADERS_TIMEOUT_MS"),
      do: {:headers_timeout_ms, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_INBOUND_BODY_TIMEOUT_MS"),
      do: {:body_timeout_ms, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_INBOUND_IDLE_TIMEOUT_MS"),
      do: {:idle_timeout_ms, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_INBOUND_TUNNEL_IDLE_TIMEOUT_MS"),
      do: {:tunnel_idle_timeout_ms, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_INBOUND_HTTP2_MAX_CONCURRENT_STREAMS"),
      do: {:http2_max_concurrent_streams, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_INBOUND_HTTP2_INITIAL_MAX_CONCURRENT_STREAMS"),
      do: {:http2_initial_max_concurrent_streams, String.to_integer(env)}
    )
  ]
  |> Enum.reject(&is_nil/1)

if inbound_overrides != [], do: config(:reactive_proxy, :inbound, inbound_overrides)

# Outbound settings (proxy -> upstream/backend servers)
# Only set when environment variables are explicitly provided.
#
# Environment variables:
# REACTIVE_PROXY_OUTBOUND_HTTP1_POOL_SIZE: HTTP/1.1 connections per tenant/host
# REACTIVE_PROXY_OUTBOUND_HTTP1_POOL_TIMEOUT_MS: Timeout to acquire connection from pool
# REACTIVE_PROXY_OUTBOUND_HTTP1_IDLE_TIMEOUT_MS: HTTP/1.1 idle connection timeout
# REACTIVE_PROXY_OUTBOUND_HTTP2_MAX_CONCURRENT_STREAMS_FALLBACK: Fallback if server doesn't advertise
# REACTIVE_PROXY_OUTBOUND_HTTP2_MAX_CONNECTIONS_PER_HOST: Max HTTP/2 connections per host
# REACTIVE_PROXY_OUTBOUND_HTTP2_BUSY_THRESHOLD: Threshold (0.0-1.0) for busy connection
# REACTIVE_PROXY_OUTBOUND_HTTP2_QUEUE_TIMEOUT_MS: Timeout for waiting in HTTP/2 queue
# REACTIVE_PROXY_OUTBOUND_RESPONSE_TIMEOUT_MS: Wait for upstream server to respond
outbound_overrides =
  [
    if(env = System.get_env("REACTIVE_PROXY_OUTBOUND_HTTP1_POOL_SIZE"),
      do: {:http1_pool_size, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_OUTBOUND_HTTP1_POOL_TIMEOUT_MS"),
      do: {:http1_pool_timeout_ms, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_OUTBOUND_HTTP1_IDLE_TIMEOUT_MS"),
      do: {:http1_idle_timeout_ms, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_OUTBOUND_HTTP2_MAX_CONCURRENT_STREAMS_FALLBACK"),
      do: {:http2_max_concurrent_streams_fallback, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_OUTBOUND_HTTP2_MAX_CONNECTIONS_PER_HOST"),
      do: {:http2_max_connections_per_host, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_OUTBOUND_HTTP2_BUSY_THRESHOLD"),
      do: {:http2_busy_threshold, String.to_float(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_OUTBOUND_HTTP2_QUEUE_TIMEOUT_MS"),
      do: {:http2_queue_timeout_ms, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_OUTBOUND_HTTP2_RETRY_MAX_ATTEMPTS"),
      do: {:http2_retry_max_attempts, String.to_integer(env)}
    ),
    if(env = System.get_env("REACTIVE_PROXY_OUTBOUND_HTTP2_RETRY_WAIT_INCREMENT_MS"),
      do: {:http2_retry_wait_increment_ms, String.to_integer(env)}
    ),
    # Support both old and new env var names for backward compatibility
    if(
      env =
        System.get_env("REACTIVE_PROXY_OUTBOUND_READ_TIMEOUT_MS") ||
          System.get_env("REACTIVE_PROXY_OUTBOUND_RESPONSE_TIMEOUT_MS"),
      do: {:read_timeout_ms, String.to_integer(env)}
    )
  ]
  |> Enum.reject(&is_nil/1)

if outbound_overrides != [], do: config(:reactive_proxy, :outbound, outbound_overrides)

# Partition-based retention configuration
# Controls how long data is kept before cleanup
config :reactive_proxy, :retention,
  min_weeks: String.to_integer(System.get_env("RETENTION_MIN_WEEKS") || "1"),
  max_weeks: String.to_integer(System.get_env("RETENTION_MAX_WEEKS") || "12"),
  default_weeks: String.to_integer(System.get_env("RETENTION_DEFAULT_WEEKS") || "4"),
  websocket_default_weeks:
    String.to_integer(
      System.get_env("WEBSOCKET_RETENTION_DEFAULT_WEEKS") ||
        System.get_env("RETENTION_DEFAULT_WEEKS") || "4"
    ),
  rule_executions_default_weeks:
    String.to_integer(
      System.get_env("RULE_EXECUTIONS_RETENTION_DEFAULT_WEEKS") ||
        System.get_env("RETENTION_DEFAULT_WEEKS") || "4"
    ),
  test_executions_default_weeks:
    String.to_integer(
      System.get_env("TEST_EXECUTIONS_RETENTION_DEFAULT_WEEKS") ||
        System.get_env("RETENTION_DEFAULT_WEEKS") || "4"
    ),
  passthrough_stats_default_weeks:
    String.to_integer(
      System.get_env("PASSTHROUGH_STATS_RETENTION_DEFAULT_WEEKS") ||
        System.get_env("RETENTION_DEFAULT_WEEKS") || "4"
    ),
  certificate_errors_default_weeks:
    String.to_integer(
      System.get_env("CERTIFICATE_ERRORS_RETENTION_DEFAULT_WEEKS") ||
        System.get_env("RETENTION_DEFAULT_WEEKS") || "4"
    ),
  performance_metrics_default_weeks:
    String.to_integer(
      System.get_env("PERFORMANCE_METRICS_RETENTION_DEFAULT_WEEKS") ||
        System.get_env("RETENTION_DEFAULT_WEEKS") || "4"
    )

# Log rotation configuration from environment variables
# These override the defaults set in config.exs
log_rotation_enabled = System.get_env("LOG_ROTATION_ENABLED", "true") == "true"
log_dir = System.get_env("LOG_DIR") || "logs"

if log_rotation_enabled do
  config :reactive_proxy, :log_rotation,
    enabled: true,
    log_dir: log_dir,
    debug: [
      filename: "debug.log",
      # Default 50MB, override with LOG_DEBUG_MAX_BYTES (in bytes)
      max_no_bytes: String.to_integer(System.get_env("LOG_DEBUG_MAX_BYTES") || "52428800"),
      # Default 3 files, override with LOG_DEBUG_MAX_FILES
      max_no_files: String.to_integer(System.get_env("LOG_DEBUG_MAX_FILES") || "3"),
      compress_on_rotate: true
    ],
    info: [
      filename: "reactive_proxy.log",
      # Default 50MB, override with LOG_INFO_MAX_BYTES (in bytes)
      max_no_bytes: String.to_integer(System.get_env("LOG_INFO_MAX_BYTES") || "52428800"),
      # Default 5 files, override with LOG_INFO_MAX_FILES
      max_no_files: String.to_integer(System.get_env("LOG_INFO_MAX_FILES") || "5"),
      compress_on_rotate: true
    ],
    error: [
      filename: "error.log",
      # Default 10MB, override with LOG_ERROR_MAX_BYTES (in bytes)
      max_no_bytes: String.to_integer(System.get_env("LOG_ERROR_MAX_BYTES") || "10485760"),
      # Default 10 files, override with LOG_ERROR_MAX_FILES
      max_no_files: String.to_integer(System.get_env("LOG_ERROR_MAX_FILES") || "10"),
      compress_on_rotate: true
    ]
else
  config :reactive_proxy, :log_rotation, enabled: false
end

# Dev/test database and port overrides from environment variables
# In dev.exs these are read at compile time, so Docker .env values
# are not picked up on restart. This block applies them at runtime.
if config_env() in [:dev, :test] do
  db_overrides =
    [
      if(env = System.get_env("DB_USER"), do: {:username, env}),
      if(env = System.get_env("DB_PASSWORD"), do: {:password, env}),
      if(env = System.get_env("DB_HOST"), do: {:hostname, env}),
      if(env = System.get_env("DB_NAME"), do: {:database, env}),
      if(env = System.get_env("DB_PORT"), do: {:port, String.to_integer(env)})
    ]
    |> Enum.reject(&is_nil/1)

  if db_overrides != [] do
    # Merge into existing config (config/3 replaces, so we must merge manually)
    for repo <- [ReactiveProxy.Repo, ReactiveProxy.TrafficRepo, ReactiveProxy.ObanRepo] do
      existing = Application.get_env(:reactive_proxy, repo, [])
      config :reactive_proxy, repo, Keyword.merge(existing, db_overrides)
    end
  end

  if env = System.get_env("PORT") do
    config :reactive_proxy, ReactiveProxyWeb.Endpoint,
      http: [ip: {0, 0, 0, 0}, port: String.to_integer(env)]
  end
end

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :reactive_proxy, ReactiveProxy.Repo,
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # TrafficRepo for high-throughput traffic inserts (synchronous_commit=off)
  # Uses same database but with async commit for faster inserts
  # Higher queue_target/interval to tolerate bursts under heavy proxy load
  config :reactive_proxy, ReactiveProxy.TrafficRepo,
    url: database_url,
    pool_size: String.to_integer(System.get_env("TRAFFIC_POOL_SIZE") || "20"),
    queue_target: 5_000,
    queue_interval: 5_000,
    socket_options: maybe_ipv6

  # ObanRepo for background jobs (keeps Oban queries out of app metrics)
  config :reactive_proxy, ReactiveProxy.ObanRepo,
    url: database_url,
    pool_size: String.to_integer(System.get_env("OBAN_POOL_SIZE") || "1"),
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"
  port = String.to_integer(System.get_env("PORT") || "4000")

  # DNS clustering for distributed Elixir nodes
  # Only configure if DNS_CLUSTER_QUERY is explicitly set and not empty
  dns_query = System.get_env("DNS_CLUSTER_QUERY")

  if dns_query && dns_query != "" do
    config :reactive_proxy, :dns_cluster_query, dns_query
  else
    config :reactive_proxy, :dns_cluster_query, nil
  end

  # LiveView signing salt - should be unique per deployment
  # Generate with: :crypto.strong_rand_bytes(8) |> Base.encode64()
  live_view_signing_salt =
    System.get_env("LIVE_VIEW_SIGNING_SALT") ||
      raise """
      environment variable LIVE_VIEW_SIGNING_SALT is missing.
      You can generate one by calling: :crypto.strong_rand_bytes(8) |> Base.encode64()
      """

  config :reactive_proxy, ReactiveProxyWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://hexdocs.pm/bandit/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0},
      port: port
    ],
    # Force SSL in production - redirect HTTP to HTTPS and set HSTS headers
    # HSTS (HTTP Strict Transport Security) tells browsers to only use HTTPS
    # This prevents man-in-the-middle attacks and protocol downgrade attacks
    force_ssl: [
      hsts: true,
      # Rewrite requests that come through a reverse proxy with X-Forwarded-Proto header
      rewrite_on: [:x_forwarded_proto]
    ],
    secret_key_base: secret_key_base,
    live_view: [signing_salt: live_view_signing_salt]

  config :reactive_proxy,
    token_signing_secret:
      System.get_env("TOKEN_SIGNING_SECRET") ||
        raise("Missing environment variable `TOKEN_SIGNING_SECRET`!")

  # ## SSL Support
  #
  # HTTPS/SSL is enforced in production via the `force_ssl` configuration above.
  # This ensures all HTTP requests are redirected to HTTPS and HSTS headers are set.
  #
  # If you need to add custom SSL certificates (not using a reverse proxy),
  # you can add the `https` key to your endpoint configuration:
  #
  #     config :reactive_proxy, ReactiveProxyWeb.Endpoint,
  #       https: [
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SSL_KEY_PATH"),
  #         certfile: System.get_env("SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # For all supported SSL configuration options, see:
  # https://hexdocs.pm/plug/Plug.SSL.html#configure/1

  # ## Configuring the mailer
  #
  # In production you need to configure the mailer to use a different adapter.
  # Here is an example configuration for Mailgun:
  #
  #     config :reactive_proxy, ReactiveProxy.Mailer,
  #       adapter: Swoosh.Adapters.Mailgun,
  #       api_key: System.get_env("MAILGUN_API_KEY"),
  #       domain: System.get_env("MAILGUN_DOMAIN")
  #
  # Most non-SMTP adapters require an API client. Swoosh supports Req, Hackney,
  # and Finch out-of-the-box. This configuration is typically done at
  # compile-time in your config/prod.exs:
  #
  #     config :swoosh, :api_client, Swoosh.ApiClient.Req
  #
  # See https://hexdocs.pm/swoosh/Swoosh.html#module-installation for details.

  # SMTP Email configuration
  if System.get_env("SMTP_RELAY") do
    config :reactive_proxy, ReactiveProxy.Mailer,
      adapter: Swoosh.Adapters.SMTP,
      relay: System.get_env("SMTP_RELAY"),
      port: String.to_integer(System.get_env("SMTP_PORT") || "587"),
      username: System.get_env("SMTP_USERNAME"),
      password: System.get_env("SMTP_PASSWORD"),
      ssl: System.get_env("SMTP_SSL") == "true",
      tls: if(System.get_env("SMTP_TLS") == "false", do: :never, else: :always),
      auth: :always,
      retries: 2,
      no_mx_lookups: false
  end
end
