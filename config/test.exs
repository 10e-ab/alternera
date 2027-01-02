import Config

config :alternera,
  token_signing_secret: "5mMEiUTkroU3kTSCk01pTfQ7YLRdXIoR",
  # Fixed token for /health controller tests (fail closed when unset)
  health_check_token: "test-health-token",
  # Tests proxy to local TestServer instances on the loopback range; allowlist
  # them so the SSRF guard on the streaming/CONNECT connect paths doesn't block
  # them at both doors (mirrors config/dev.exs).
  ssrf_connect_allowlist: ["localhost@both", "127.0.0.1@both"],
  # The licensable edition, licensed through configuration, so super admin
  # bypasses work. Tests scope either flag with `Licensing.put_test_override/2`.
  pro_edition: true,
  pro: true,
  # Enable test mode for testing features
  test_mode_enabled: true,
  # Enable dev routes in test so we can verify they require authentication
  dev_routes: true,
  # Enable the operator dashboards so route_protection_test can verify their
  # auth behavior (with the flags off they 404 before auth runs)
  live_dashboard_enabled: true,
  oban_dashboard_enabled: true,
  features: %{
    probes_enabled: false,
    scenarios_enabled: false,
    observatory_enabled: true
  }

# The assistant's coding agent is the test double in test/support/fake_agent
# (spec 057), never a real install found on the developer's PATH.
config :alternera,
  assistant_executable: Path.expand("../test/support/fake_agent/fake_agent.sh", __DIR__)

# No compile in the background after an environment's activation
# (`Pipelines.EnvironmentCompiles`): it would outlive its test. Tests that
# want one call `EnvironmentCompiles.compile/2`.
config :alternera, environment_compiles: false

# No suggested next message after a test's turns (an extra request or agent
# run each); the tests of it open their server with `suggest?: true`.
config :alternera, assistant_suggest_next: false

# Boot-time local-target seeding (027) would commit OUTSIDE the ExUnit
# sandbox and leak a row into the test DB — seeder tests call seed/1 directly.
config :alternera, observatory_seed_local_target: false

# Likewise the boot refresh of old exchange copies
# (`Pipelines.ExchangeCopyRefresh`); its test calls run/0 directly.
config :alternera, refresh_exchange_copies_on_boot: false

# The metrics aggregator (`Telemetry.PerformanceMetrics`) is off until a test
# enables it. On, its flush every minute writes through the sandbox
# connection of whichever serial test runs then, and it exits if that test
# ends first, failing the next test that calls it.
config :alternera, performance_metrics_on_boot: false

# And the boot rekeying of client key hashes (`Accounts.ClientKeyRekey`).
config :alternera, rekey_client_keys_on_boot: false

# Memory pressure leaves the held-bytes budget's limit alone
# (`Proxy.MemoryPressure`): a test that sets one keeps it, and a suite's
# own memory never lowers it under another test.
config :alternera, pool_internals: [memory_pressure_budget: false]

# A pipeline that warns on a body over its limit raises no notification
# from the suite (`Pipelines.OverLimitNotices`); its test starts its own.
config :alternera, over_limit_notices: false

# The flow view draws a draft's burst of changes once it settles; tests
# wait this out (`FlowStepEditorTest.settle/1`).
config :alternera, flow_follow_draft_ms: 10

# The Workbench's pause before callers' previews follow a called
# pipeline's draft: long, so only a test's own `:workbench_called_drafts`
# ends it (`WorkbenchCalledDraftsTest`); at 500 ms a slow runner saw it
# end before the test asserted it had not.
config :alternera, workbench_called_drafts_ms: 60_000

# A save outside the flow runs the pipeline's tests off the saving process,
# where a test's sandbox cannot follow.
config :alternera, pipeline_tests_after_save: false

# Same rationale for the exchange buffer (on everywhere else): its flusher is a
# long-lived GenServer, so buffered rows would be inserted from a process that
# is not the test's sandbox owner, and only after a flush tick — tests that
# record an exchange and read it back would see nothing. Off, HttpExchangeRecorder
# inserts inline on the caller's connection; the buffered path is covered by
# tests that start the buffer themselves.
config :alternera, exchange_buffer_enabled: false

# The connection buffer likewise: off, ConnectionRecorder writes each row from a
# process on the test's sandbox allowance.
config :alternera, connection_buffer_enabled: false

# The execution buffer likewise: off, Pipelines.Engine writes each exchange's
# executions from a task on the test's sandbox allowance.
config :alternera, pipeline_execution_buffer_enabled: false

# The trigger engine starts no runners in the suite; its tests drive a
# `Pipelines.Triggers.Runner` themselves.
config :alternera, pipeline_triggers_enabled: false

# A real ladder for direct recording writers, zeroed: the retries actually run,
# so the suite exercises the production shape, but no test pays wall-clock for
# them. The failure that used to make this expensive — DBConnection.Ownership-
# Error from a process that owns no sandbox connection — is now skipped by
# RecordingRetry.insert_with_retry/3 itself rather than papered over here.
config :alternera, :recording_retry, direct_backoffs_ms: [0, 0, 0]

# ClientIdentityStore's periodic reload (028) would query the DB from the
# store's own process — outside every test's sandbox connection. Tests rely
# on the write-hook refresh, which runs in the writing (= test) process.
config :alternera, Alternera.SSL.ClientIdentityStore, refresh_interval_ms: :disabled

# Same rationale for the 029 inbound-cert store: periodic reload and the boot
# initial load would query outside the test sandbox; tests use the write-hook
# refresh, which runs in the writing (= test) process.
config :alternera, Alternera.SSL.ProxyClientCertStore, refresh_interval_ms: :disabled

# The WebSocket session-stats sweeper's periodic tick would bulk-UPDATE from
# its own process — outside every test's sandbox connection. Tests drive it
# with WebSocketSessionStatsSweeper.sweep_now/0 instead.
config :alternera, Alternera.Proxy.WebSocketSessionStatsSweeper, sweep_interval_ms: :disabled

# The pipeline store sweeper's pass over persistent stores would DELETE from
# its own process, outside every test's sandbox connection. Tests call
# Store.Persistent.sweep_expired/0 themselves.
config :alternera, Alternera.Pipelines.Store.Sweeper, sweep_persistent: false

# Nor do the copies of persistent stores follow the database by themselves:
# tests call Store.Copies.Sync and Store.Copies.WriteBack.
config :alternera, Alternera.Pipelines.Store.Copies, follow: false

# The sign-in copy's loader reads no tenant's pipelines ahead: its process
# would use the sandbox past the end of a test.
config :alternera, :sign_in_copy_warms_tenants, false

# The rows behind the caches are kept (`Alternera.KeptReads`) only by a test
# that turns the offline mode on: they are of the whole node, and another
# test's rows would answer for this one's.
config :alternera, :keep_reads_at_first, false

# A test turns the Database offline mode on in this node's snapshot only. The
# re-read each minute would find it off in the database, and turn it off under
# the test.
config :alternera, :database_offline_mode_reload_interval_ms, 86_400_000

# Same rationale again for the 029 endpoint-certificate boot provisioner: a
# boot-time Task calling EndpointCertificateProvisioner.ensure_provisioned/1
# would commit OUTSIDE the ExUnit sandbox and leak a row into the test DB —
# EndpointCertificateProvisioner tests call it directly instead.
config :alternera, :secure_ingress, provision_endpoint_cert: false

# `Licensing.Loader`'s periodic reload re-reads a store that is empty in a
# test, and nothing tests it through the timer. Left at a minute it fired
# during the suite: a reload landing in a database checkout whose owner (a
# test that just ended) had exited killed the loader, and the restarted
# loader then spent up to 30 s in `init/1` retrying its boot read with no
# checkout, where `:sys.suspend/1` cannot reach it - so
# `LicenseFixtures.pause_loader/1` raised "could not be suspended" on CI.
# A day is longer than any test run.
config :alternera, :license_reload_interval_ms, :timer.hours(24)

# Lets tests scope :features / :pro overrides to their own process tree
# (`Licensing.put_test_override/2`) instead of mutating the global app env,
# so feature-gate tests can run `async: true`. Compiled out in every other env.
config :alternera, :licensing_test_overrides, true

# The same, for keys read through `Alternera.ScopedEnv.get/2`
# (`ScopedEnv.put_test_override/2`). Compiled out in every other env.
config :alternera, :scoped_env_test_overrides, true

# The sign-in throttle's counters are node-wide, and async tests fail
# sign-ins for the same Free-mode `admin` in parallel; they would throttle
# each other. Tests of the throttle switch it on for their own process tree
# with `ScopedEnv.put_test_override(:sign_in_throttle, enabled: true)`.
config :alternera, :sign_in_throttle, enabled: false

# The token fetch retries a transport error after 1s and then 2s; the retry
# tests would sleep through all of it.
config :alternera, Alternera.Email.OAuthToken, backoff_ms: [10, 20]

# A token fetched within the renewal cooldown is not renewed for a 401
# (`Testing.AuthTokenCache`, 5 s by default); the renewal tests answer 401
# to a token they fetched a moment ago. The cooldown's own test sets it.
config :alternera, Alternera.Testing.AuthTokenCache, renew_cooldown_ms: 0

config :bcrypt_elixir, log_rounds: 1
# Hash each distinct user password once per BEAM (test/support/memo_hash_provider.ex).
config :alternera, :user_hash_provider, Alternera.Test.MemoHashProvider

# Each test BEAM keeps its body files in a folder of its own, which
# test/test_helper.exs empties when the run starts. In priv/body_storage,
# shared with the dev server and never emptied, they had grown to 2,700
# tenant folders, and a scan of every tenant's spool grew with them.
config :alternera, :storage_paths,
  body_storage_dir: "tmp/test_body_storage#{System.get_env("MIX_TEST_PARTITION")}",
  recording_spool_dir: "tmp/test_recording_spool#{System.get_env("MIX_TEST_PARTITION")}"

# A developer's or a runner's disk may have less free than an installation
# keeps, which would cut every spilled body short.
config :alternera, :storage_limits, min_free_disk_bytes: 0

config :ash, policies: [show_policy_breakdowns?: true], disable_async?: true

# Disable proxy server in test environment
System.put_env("DISABLE_PROXY_SERVER", "true")

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information. config/runtime.exs appends it to
# the database name, not this file: Mix recompiles the whole app when its
# compile-time config differs from the build's, so a partition named here
# made every CI shard recompile the _build it had restored.
# Every sandbox checkout pins one real Postgres backend for the length of the
# test, so a repo's pool has to cover the tests that check it out CONCURRENTLY
# — not the whole suite. `Repo` is checked out by every test, so it needs
# `max_cases`. The other three are opt-in per `DataCase.setup_sandbox/1` tags
# and only a handful of files carry them, nearly all `async: false` and
# therefore serialized.
#
# This matters beyond tidiness: four `max_cases` pools meant ONE `mix test`
# opened 80 backends. Against a `max_connections=200` server also serving a dev
# instance (34) and any second app, two concurrent runs could not both start.
#
# ExUnit's concurrency IS `max_cases`, so the pool is derived from it rather
# than from a second copy of ExUnit's default formula. The two used to agree
# only by both hardcoding `schedulers_online() * 2`, which would have drifted
# silently the day ExUnit changed its default. Set here rather than in
# `test_helper.exs` because the pool is sized when the repo starts, which is
# before `ExUnit.start/1` runs — `ExUnit.configuration/0` reads this app env
# (`ExUnit.max_cases/1` prefers a configured value over its own default).
#
# `mix test --max-cases N` still overrides ExUnit alone: lowering it is safe,
# raising it above `pool_size` is not.
max_cases = System.schedulers_online() * 2
config :ex_unit, max_cases: max_cases

# Headroom over `max_cases`, not a bigger concurrency budget. `Sandbox.stop_owner/1`
# stops the owner process, but the proxy holding its real connection only checks
# that connection back in once it observes the owner's DOWN — so during teardown
# the connections HELD briefly exceed the tests RUNNING. At exactly `max_cases`
# the next test's checkout can lose that race, and a proxy whose first checkout
# is dropped dies, failing the test with `(EXIT) no process` from
# `Holder.checkout` rather than anything that names the real cause.
db_pool_size = max_cases + 4

# A test shares its one sandbox connection with every process it starts, so a
# checkout waits while another of them holds it. DBConnection's queue drops a
# wait past `queue_target` (50 ms) once its interval (1 s) has seen one: on a
# loaded machine a LiveView query held the connection 121 ms and the test's
# own read was dropped ("connection not available and request was dropped
# from queue"). Waiting is what a test wants; a stuck holder still fails at
# the sandbox's ownership timeout.
db_queue = [queue_target: 1_000, queue_interval: 10_000]

config :alternera, Alternera.Repo,
  username: "postgres",
  password: "postgres",
  hostname: System.get_env("DATABASE_HOST") || System.get_env("DB_HOST") || "localhost",
  database: "alternera_test",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: db_pool_size,
  queue_target: db_queue[:queue_target],
  queue_interval: db_queue[:queue_interval]

# TrafficRepo for high-throughput traffic inserts (synchronous_commit=off).
# Opt-in via `@moduletag :use_traffic_repo` (about 120 files, over 40 of them
# async). Every test of such a module checks out a TrafficRepo connection for
# its whole run, so the pool is sized like Repo's: a pool smaller than the
# async tests running drops their checkouts (`queue_timeout` in setup).
config :alternera, Alternera.TrafficRepo,
  username: "postgres",
  password: "postgres",
  hostname: System.get_env("DATABASE_HOST") || System.get_env("DB_HOST") || "localhost",
  database: "alternera_test",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: db_pool_size,
  queue_target: db_queue[:queue_target],
  queue_interval: db_queue[:queue_interval]

# SearchRepo for search queries (separate pool, higher statement_timeout).
# Opt-in via `@moduletag :use_search_repo`, and application code should never
# need it here — see the `:search_repo` override below.
config :alternera, Alternera.SearchRepo,
  username: "postgres",
  password: "postgres",
  hostname: System.get_env("DATABASE_HOST") || System.get_env("DB_HOST") || "localhost",
  database: "alternera_test",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 2

# Route search reads through the sandboxed main Repo in tests so they can see
# rows inserted inside the test's sandbox transaction (SearchRepo's separate
# sandbox connection cannot). Read from application env by BOTH
# `SearchLive.search_repo/0` and `Timeline.repo/0`, which is what lets the
# LiveView process and its spawned timeline tasks honour it — a process
# dictionary override could not reach either.
config :alternera, :search_repo, Alternera.Repo

# Same escape hatch for pipeline-execution writes, which `Pipelines.Engine` sends
# to TrafficRepo from a `Task` — the assertions that read them back run on the
# main Repo's sandbox connection and cannot see TrafficRepo's transaction.
config :alternera, :traffic_repo, Alternera.Repo

# ObanRepo for background jobs (keeps Oban queries out of app metrics).
# Opt-in via `@moduletag :use_oban_repo` — 6 files, 5 of them async: false.
# Oban itself issues no queries in this env: `testing: :inline` selects
# `Oban.Engines.Inline`, which runs jobs in-process and never touches the DB.
config :alternera, Alternera.ObanRepo,
  username: "postgres",
  password: "postgres",
  hostname: System.get_env("DATABASE_HOST") || System.get_env("DB_HOST") || "localhost",
  database: "alternera_test",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 4

# The resource packages (spec 069). The first-party finance package is
# opt-in everywhere else; the tests host it. `Alternera.Resource.Repo`
# is not started here: its default dynamic repo is the main Repo, so resource
# queries run on the test's sandbox connection. A second sandboxed connection
# cannot work: a tenant inserted on Repo's is uncommitted, and the foreign key
# from a resource row on the other waits for it (research R3).
config :alternera, :resource_domains, [Alternera.Resources.Finance]
config :alternera_resource_sdk, :dynamic_repo, Alternera.Repo
config :alternera_resource_sdk, Alternera.Resource.Repo, database: "alternera_test"
# The boot-time sweep would write outside the sandbox; the tests call it.
config :alternera, :sweep_resource_tenants_on_boot, false

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :alternera, AlterneraWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "naCExgXH3fUD99JpZ8qPfcViexEtEPwViSRTnH6UFNuIYG3ghQG1M9AZ3RNxWCDW",
  server: false

# In test we don't send emails
config :alternera, Alternera.Mailer, adapter: Swoosh.Adapters.Test

# Alternera.Email normally builds a per-call SMTP config from
# Alternera.SystemSettings.email/0 and calls Mailer.deliver(email, config) —
# in test that would bypass the Swoosh.Adapters.Test adapter configured just
# above. This tells it to call Mailer.deliver(email) with no override instead,
# so mail keeps landing in the Test adapter's mailbox.
config :alternera, :email_delivery, :configured_mailer

# Alternera.SystemSettings.email/0's test-environment fallback (see its
# moduledoc): when no installation_settings row exists and no test has called
# SystemSettings.put_test_override(:email, ...), email reads as enabled with
# this sender identity — so the wider suite's confirmation/reset/change-email
# mail tests (Swoosh.Adapters.Test) keep passing without every one of them
# configuring email explicitly.
config :alternera, :system_settings_test_email_default, %{
  enabled: true,
  sender_name: "Alternera",
  sender_address: "noreply@example.com"
}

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
config :alternera, Oban,
  testing: :inline,
  queues: false,
  plugins: false

# SocketMonitor keeps ticking for the whole suite. Its notification writes
# would come from a process the ExUnit sandbox never checked out, so the
# notification side is off here; the unit test turns it back on per-test.
config :alternera, :monitoring, socket_monitor_notifications: false

# An editing session (feature 055) waits this long after its last client
# left before it stops. Every LiveView test that opens the pipeline editor
# starts one; at the production ten minutes they would fill
# `Editing.SessionSupervisor`'s 200 children within a run.
config :alternera, :editing_idle_ms, 100

# A new tenant's default conventions (`Pipelines.Conventions.seed_defaults/1`):
# off for fixture tenants, which would otherwise refuse every pipeline a test
# saves over MCP without tests. The tests about the default turn it on.
config :alternera, :seed_default_conventions, false

# Usage plans: the plan copy's boot load and broadcast reloads, and the quota
# flusher's tick, would query outside every test's sandbox. Tests call
# `ClientLimits.Plans.reload/1` and `ClientLimits.Flusher.flush/1` instead.
config :alternera, :client_limits,
  client_limits_flush_ms: 5_000,
  client_quota_retention_days: 90,
  plans_autoload: false,
  flusher_tick: false

# The client use flusher's tick would write outside every test's sandbox;
# tests call `ClientUse.Flusher.flush/1`.
config :alternera, :client_use, flusher_tick: false

# A `call/3` plugin's reads, templates and writes outside its signature raise
# in tests (`Alternera.Plugin.Inputs`), so a signature that
# under-declares shows in the plugin's own tests.
config :alternera_plugin_sdk, :strict_inputs, true

# The WebAssembly port runtime, the language steps' default, warms one host
# process at start instead of one per processor: the suite runs in several
# VMs at once (`scripts/run_parallel_tests.sh`, the CI shards), each with its
# own pool. It still grows on demand to as many as the node's default would
# allow (`Runtime.Port.Pool`: four times the slot limit).
config :alternera_plugin_wasm_framework,
  port_min: 1,
  port_max: 4 * System.schedulers_online()

# Source plugins a source trigger may name although they are not
# installed (`Pipelines.Triggers.Source`): an in-memory queue for the tests.
config :alternera, :trigger_test_sources, %{
  "memory_queue" => Alternera.MemoryQueuePlugin
}

# Tests reach a bare repository on disk (`Pipelines.Git`); installations do
# not: a local path or file:// would read the machine's own files.
config :alternera, :git_allowed_protocols, ~w(ssh https file)

# Mail forwarded to Alternera (plan 072 phase 8).
config :alternera, Alternera.MailAddresses, domain: "mail.test"
config :alternera, AlterneraWeb.MailInboundController, secret: "test-mail-secret"
config :alternera, Alternera.Alerts.Mail, async: false
config :alternera, Alternera.Intakes.Mail, async: false
config :alternera, Alternera.Conversations.Mail, async: false
config :alternera, Alternera.Landscape.PersonMail, async: false
