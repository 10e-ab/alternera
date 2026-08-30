import Config

config :reactive_proxy,
  token_signing_secret: "5mMEiUTkroU3kTSCk01pTfQ7YLRdXIoR",
  # Fixed token for /health controller tests (fail closed when unset)
  health_check_token: "test-health-token",
  # Tests proxy to local TestServer instances on the loopback range; allowlist
  # them so the SSRF guard on the streaming/CONNECT connect paths doesn't block
  # them (mirrors config/dev.exs).
  ssrf_connect_allowlist: ["localhost", "127.0.0.1"],
  # Enable PRO features in test so super admin bypasses work
  pro: true,
  # Enable test mode for testing features
  test_mode_enabled: true,
  # Enable dev routes in test so we can verify they require authentication
  dev_routes: true,
  # Enable the operator dashboards so route_protection_test can verify their
  # auth behavior (with the flags off they 404 before auth runs)
  live_dashboard_enabled: true,
  oban_dashboard_enabled: true,
  # Run ConnectionRecorder writes inline so they participate in the SQL
  # sandbox transaction (production uses Task.start for non-blocking writes).
  sync_connection_recorder: true,
  features: %{
    probes_enabled: false,
    scenarios_enabled: false,
    observatory_enabled: true
  }

# Boot-time local-target seeding (027) would commit OUTSIDE the ExUnit
# sandbox and leak a row into the test DB — seeder tests call seed/1 directly.
config :reactive_proxy, observatory_seed_local_target: false

# Same rationale for the exchange buffer (on everywhere else): its flusher is a
# long-lived GenServer, so buffered rows would be inserted from a process that
# is not the test's sandbox owner, and only after a flush tick — tests that
# record an exchange and read it back would see nothing. Off, HttpExchangeRecorder
# inserts inline on the caller's connection; the buffered path is covered by
# tests that start the buffer themselves.
config :reactive_proxy, exchange_buffer_enabled: false

# A real ladder for direct recording writers, zeroed: the retries actually run,
# so the suite exercises the production shape, but no test pays wall-clock for
# them. The failure that used to make this expensive — DBConnection.Ownership-
# Error from a process that owns no sandbox connection — is now skipped by
# RecordingRetry.insert_with_retry/3 itself rather than papered over here.
config :reactive_proxy, :recording_retry, direct_backoffs_ms: [0, 0, 0]

# ClientIdentityStore's periodic reload (028) would query the DB from the
# store's own process — outside every test's sandbox connection. Tests rely
# on the write-hook refresh, which runs in the writing (= test) process.
config :reactive_proxy, ReactiveProxy.SSL.ClientIdentityStore, refresh_interval_ms: :disabled

# Same rationale for the 029 inbound-cert store: periodic reload and the boot
# initial load would query outside the test sandbox; tests use the write-hook
# refresh, which runs in the writing (= test) process.
config :reactive_proxy, ReactiveProxy.SSL.ProxyClientCertStore, refresh_interval_ms: :disabled

# The WebSocket session-stats sweeper's periodic tick would bulk-UPDATE from
# its own process — outside every test's sandbox connection. Tests drive it
# with WebSocketSessionStatsSweeper.sweep_now/0 instead.
config :reactive_proxy, ReactiveProxy.Proxy.WebSocketSessionStatsSweeper,
  sweep_interval_ms: :disabled

# Same rationale again for the 029 endpoint-certificate boot provisioner: a
# boot-time Task calling EndpointCertificateProvisioner.ensure_provisioned/1
# would commit OUTSIDE the ExUnit sandbox and leak a row into the test DB —
# EndpointCertificateProvisioner tests call it directly instead.
config :reactive_proxy, :secure_ingress, provision_endpoint_cert: false

# Lets tests scope :features / :pro overrides to their own process tree
# (`Licensing.put_test_override/2`) instead of mutating the global app env,
# so feature-gate tests can run `async: true`. Compiled out in every other env.
config :reactive_proxy, :licensing_test_overrides, true

config :bcrypt_elixir, log_rounds: 1
config :ash, policies: [show_policy_breakdowns?: true], disable_async?: true

# Disable proxy server in test environment
System.put_env("DISABLE_PROXY_SERVER", "true")

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :reactive_proxy, ReactiveProxy.Repo,
  username: "postgres",
  password: "postgres",
  hostname: System.get_env("DATABASE_HOST") || System.get_env("DB_HOST") || "localhost",
  database: "reactive_proxy_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# TrafficRepo for high-throughput traffic inserts (synchronous_commit=off)
config :reactive_proxy, ReactiveProxy.TrafficRepo,
  username: "postgres",
  password: "postgres",
  hostname: System.get_env("DATABASE_HOST") || System.get_env("DB_HOST") || "localhost",
  database: "reactive_proxy_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# SearchRepo for search queries (separate pool, higher statement_timeout)
config :reactive_proxy, ReactiveProxy.SearchRepo,
  username: "postgres",
  password: "postgres",
  hostname: System.get_env("DATABASE_HOST") || System.get_env("DB_HOST") || "localhost",
  database: "reactive_proxy_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# Route SearchLive reads through the sandboxed main Repo in tests so search
# queries can see rows inserted inside the test's sandbox transaction
# (SearchRepo's separate sandbox connection cannot). Same escape hatch as
# Timeline.repo/0 (Process :timeline_repo, set in DataCase).
config :reactive_proxy, :search_repo, ReactiveProxy.Repo

# Same escape hatch for rule-execution writes, which `RoutingRuleEngine` sends
# to TrafficRepo from a `Task` — the assertions that read them back run on the
# main Repo's sandbox connection and cannot see TrafficRepo's transaction.
config :reactive_proxy, :traffic_repo, ReactiveProxy.Repo

# ObanRepo for background jobs (keeps Oban queries out of app metrics)
config :reactive_proxy, ReactiveProxy.ObanRepo,
  username: "postgres",
  password: "postgres",
  hostname: System.get_env("DATABASE_HOST") || System.get_env("DB_HOST") || "localhost",
  database: "reactive_proxy_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :reactive_proxy, ReactiveProxyWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "naCExgXH3fUD99JpZ8qPfcViexEtEPwViSRTnH6UFNuIYG3ghQG1M9AZ3RNxWCDW",
  server: false

# In test we don't send emails
config :reactive_proxy, ReactiveProxy.Mailer, adapter: Swoosh.Adapters.Test

# Disable swoosh api client as it is only required for production adapters
config :swoosh, :api_client, false

# Suppress most logs during tests for clean output
# Set to :none to completely silence logs, or :error to only see errors
config :logger, level: :none

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Configure Oban for test environment
config :reactive_proxy, Oban,
  testing: :inline,
  queues: false,
  plugins: false

# SocketMonitor keeps ticking for the whole suite. Its notification writes
# would come from a process the ExUnit sandbox never checked out, so the
# notification side is off here; the unit test turns it back on per-test.
config :reactive_proxy, :monitoring, socket_monitor_notifications: false
