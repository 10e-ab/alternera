import Config

# Safe environment variable parsing helpers.
# Return nil when the env var is unset; raise with the var name on bad values.
# Note: these validate format (strict integer/float, no trailing chars) but not
# range. Range validation is intentionally left to each consumer (Ash constraints,
# GenServer init, etc.) since valid ranges differ per setting.
env_int = fn env_var ->
  case System.get_env(env_var) do
    nil ->
      nil

    val ->
      case Integer.parse(val) do
        {int, ""} -> int
        _ -> raise ArgumentError, "expected #{env_var} to be an integer, got: #{inspect(val)}"
      end
  end
end

env_int_or = fn env_var, default ->
  case env_int.(env_var) do
    nil -> default
    val -> val
  end
end

# An integer that may not be below `min`: a wait of 0 or less would not wait.
env_int_min = fn env_var, min ->
  case env_int.(env_var) do
    nil ->
      nil

    val when val >= min ->
      val

    val ->
      raise ArgumentError, "expected #{env_var} to be at least #{min}, got: #{val}"
  end
end

env_float = fn env_var ->
  case System.get_env(env_var) do
    nil ->
      nil

    val ->
      case Float.parse(val) do
        {float, ""} -> float
        _ -> raise ArgumentError, "expected #{env_var} to be a float, got: #{inspect(val)}"
      end
  end
end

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
#     PHX_SERVER=true bin/alternera_server start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :alternera, AlterneraWeb.Endpoint, server: true
end

# Cloak encryption vault configuration
# CLOAK_KEY must be a Base64-encoded 32-byte key.
# Generate with: 32 |> :crypto.strong_rand_bytes() |> Base.encode64()
#
# The key MUST be stable across restarts: values encrypted under a previous key
# cannot be decrypted (Cloak surfaces this as the atom :error — see
# Alternera.Vault.safe_decrypt/1). Only dev/test fall back to a FIXED,
# world-readable key (fine there: it only guards local dev data, and a per-boot
# random key would brick every stored secret on every restart). Every other env
# — prod and anything else — refuses to boot without CLOAK_KEY, so a new or
# misconfigured environment fails closed rather than silently using the
# world-readable key.
cloak_key =
  System.get_env("CLOAK_KEY") ||
    if config_env() in [:dev, :test] do
      # Fixed dev/test-only key — NOT a secret, never use in production.
      #
      # NOTE: reaching this fallback means secrets at rest are encrypted under a
      # key committed to this repository, i.e. not confidential against anyone
      # holding a clone plus the database. It is a dev convenience, not a
      # security posture. Set CLOAK_KEY in .env even in dev.
      "ZGV2LW9ubHktY2xvYWsta2V5LTMyLWJ5dGVzLWxvbmc="
    else
      raise """
      environment variable CLOAK_KEY is missing.
      Generate one with: 32 |> :crypto.strong_rand_bytes() |> Base.encode64()
      """
    end

# The key that EXISTING ciphertexts were written under, kept decrypt-only so a
# CLOAK_KEY rotation does not strand them. On a deployment migrating off the
# dev fallback this is that fallback — spelled out rather than read from the
# environment because it is not a secret, it is what we are migrating away
# from. Set RETIRED_CLOAK_KEY when rotating away from a real key instead.
retired_cloak_key =
  System.get_env("RETIRED_CLOAK_KEY") ||
    if config_env() in [:dev, :test] do
      # dev/test data predating the V2 tag was written under the committed
      # fallback below, which is what a dev instance is migrating OFF.
      "ZGV2LW9ubHktY2xvYWsta2V5LTMyLWJ5dGVzLWxvbmc="
    else
      # Anywhere else, data predating the V2 tag was written under the CURRENT
      # key — the V1 tag was the only tag that ever existed, so no rotation has
      # happened. The retired cipher MUST therefore use `cloak_key`, or every
      # existing ciphertext becomes undecryptable (Cloak.MissingCipher, since
      # cipher lookup matches on the tag) the moment this config deploys.
      # Set RETIRED_CLOAK_KEY explicitly only when genuinely rotating away from
      # a previous key.
      cloak_key
    end

# Cipher ORDER matters. `Cloak.Vault.encrypt/2` takes the list HEAD
# (deps/cloak/lib/cloak/vault.ex:307) — the `default:` label does not select the
# encryptor, position does — so the first entry encrypts every new write.
# Decryption is tag-keyed instead: `AES.GCM.encrypt/2` prepends its `tag` to the
# ciphertext (ciphers/aes_gcm.ex:42-49) and the vault picks whichever cipher's
# `can_decrypt?/2` matches that tag (vault.ex:371-375), erroring with
# `Cloak.MissingCipher` if none does. So V2 first + V1 retained means new writes
# use the new key while old V1 ciphertexts keep decrypting.
#
# This is why rotating a key WITHOUT a new tag is unsafe: `can_decrypt?` still
# matches on the old tag, the cipher is selected, and the AEAD check then fails
# inside decrypt — the `{:ok, :error}` case `Vault.safe_decrypt/1` exists to
# catch. Never change a key in place; add a tag.
#
# Drop the retired entry once nothing in the database decrypts as V1.
# The tags are configurable so a SECOND rotation is possible without a code
# change. Rotating with `RETIRED_CLOAK_KEY` alone is only safe the first time:
# every write since this config landed carries `AES.GCM.V2`, so pointing V2 at
# a new key would select the V2 cipher for those existing rows and then fail
# the AEAD check — every secret in the database unreadable at once. A rotation
# is therefore always "new key, NEW tag":
#
#   CLOAK_KEY=<new>  CLOAK_TAG=AES.GCM.V3
#   RETIRED_CLOAK_KEY=<old>  RETIRED_CLOAK_TAG=AES.GCM.V2
cloak_tag = System.get_env("CLOAK_TAG") || "AES.GCM.V2"
retired_cloak_tag = System.get_env("RETIRED_CLOAK_TAG") || "AES.GCM.V1"

if retired_cloak_key && cloak_tag == retired_cloak_tag do
  raise """
  CLOAK_TAG and RETIRED_CLOAK_TAG are both "#{cloak_tag}".

  Two ciphers cannot share a tag: decryption is selected BY the tag, so the
  active key would be chosen for ciphertexts written under the retired one and
  fail authentication — every encrypted column unreadable.

  When rotating, give the new key a new tag (e.g. CLOAK_TAG=AES.GCM.V3) and set
  RETIRED_CLOAK_TAG to the tag the existing rows carry. See
  docs/CLOAK_KEY_MIGRATION_RUNBOOK.md.
  """
end

vault_ciphers =
  [
    default: {
      Cloak.Ciphers.AES.GCM,
      tag: cloak_tag, key: Base.decode64!(cloak_key), iv_length: 12
    }
  ] ++
    if retired_cloak_key do
      [
        retired: {
          Cloak.Ciphers.AES.GCM,
          tag: retired_cloak_tag, key: Base.decode64!(retired_cloak_key), iv_length: 12
        }
      ]
    else
      []
    end

config :alternera, Alternera.Vault, ciphers: vault_ciphers

# Bearer token for the /health monitoring endpoint. When unset, /health
# rejects every request (fail closed) — dev/test set a fixed token in
# dev.exs/test.exs.
if health_token = System.get_env("HEALTH_CHECK_TOKEN") do
  config :alternera, :health_check_token, health_token
end

# Storage path configuration from environment variables
# These override the defaults set in config.exs
storage_paths = [
  ssl_certs_dir:
    System.get_env("SSL_CERTS_DIR") ||
      Application.get_env(:alternera, :storage_paths)[:ssl_certs_dir],
  ca_cert_file:
    System.get_env("CA_CERT_FILE") ||
      Application.get_env(:alternera, :storage_paths)[:ca_cert_file],
  body_storage_dir:
    System.get_env("BODY_STORAGE_DIR") ||
      Application.get_env(:alternera, :storage_paths)[:body_storage_dir],
  # Recordings on disk while the database is away; beside the body files when unset.
  recording_spool_dir:
    System.get_env("ALTERNERA_RECORDING_SPOOL_DIR") ||
      Application.get_env(:alternera, :storage_paths)[:recording_spool_dir],
  mcp_export_dir:
    System.get_env("MCP_EXPORT_DIR") ||
      Application.get_env(:alternera, :storage_paths)[:mcp_export_dir],
  assistant_dir:
    System.get_env("ASSISTANT_DIR") ||
      Application.get_env(:alternera, :storage_paths)[:assistant_dir]
]

config :alternera, storage_paths: storage_paths

# PROXY protocol configuration
# Set PROXY_PROTOCOL_ENABLED=true to enable PROXY protocol v1 header parsing
# on the forward port. This is typically needed when running behind a load
# balancer like Fly.io's proxy. The reverse listeners do not follow it: they
# have ALTERNERA_REVERSE_PROXY_PROXY_PROTOCOL, below.
config :alternera,
  proxy_protocol_enabled: System.get_env("PROXY_PROTOCOL_ENABLED") == "true"

# The web port's equivalent: addresses or CIDR blocks (comma-separated) of the
# HTTP-terminating proxies in front of the Phoenix endpoint, e.g.
# WEB_TRUSTED_PROXIES=10.0.0.0/8,192.168.1.5. Only a request whose socket peer
# matches has its client address read from X-Forwarded-For
# (AlterneraWeb.Plugs.ClientIp); unset — the default — leaves
# conn.remote_ip as the peer address for everyone, which is what an endpoint
# with nothing in front of it wants. The raw string is parsed (and a malformed
# entry raised on) by Alternera.Application at boot: a release's config
# provider runs before the application's own modules are loadable, so it
# cannot happen here.
config :alternera, web_trusted_proxies: System.get_env("WEB_TRUSTED_PROXIES")

# The name a release directory records as where it was written
# (`ExportImport.ReleaseDirectory`, `source.installation`). Unset, the
# machine's host name, which in a container is its id: set it where
# releases travel between machines.
if name = System.get_env("INSTALLATION_NAME") do
  config :alternera, installation_name: name
end

# ALTERNERA_PRO=true makes this the licensable edition: the licence-key
# form, the admin panel's License tab and the gated parts of the user guide
# are shown, and a key entered in the web UI (first-run setup, the tenant
# page's Configuration tab or the License tab) and stored in the database is
# what turns features on; `Alternera.Licensing.Loader` verifies it after
# the Repo starts. The variable licenses nothing by itself. Unset, or any
# other value, is the Free edition: no key form, the gated sections of the
# guide hidden, and a stored key ignored. No environment variable carries a
# key, and the `:pro` flag (licensed without a key) is dev/test only.
if env = System.get_env("ALTERNERA_PRO") do
  config :alternera, pro_edition: env == "true"
end

# Mail forwarded to Alternera (plan 072 phase 8). ALTERNERA_MAIL_DOMAIN is the
# domain of the addresses a system and a request receive mail at
# (`<key>.<tenant slug>@<domain>`); the mail server for that domain hands each
# message on to POST /api/mail/inbound with the header Alternera-Mail-Secret
# set to ALTERNERA_MAIL_INBOUND_SECRET. Without the domain no address is shown;
# without the secret the endpoint refuses every mail.
if domain = System.get_env("ALTERNERA_MAIL_DOMAIN") do
  config :alternera, Alternera.MailAddresses, domain: domain
end

if secret = System.get_env("ALTERNERA_MAIL_INBOUND_SECRET") do
  config :alternera, AlterneraWeb.MailInboundController, secret: secret
end

# SSRF connect allowlist — hosts exempt from the loopback/private-address block
# on upstream/CONNECT dials. Empty by default in a release (config.exs), which
# blocks loopback upstreams. An entry is `host[:port][@forward|@reverse|@both]`
# and answers for a reverse site's upstream alone unless it names a door.
# dev/test allow "localhost@both,127.0.0.1@both" so the load/system test
# suites (mock upstreams on loopback, reached through both doors) work. Set
# this env var (comma-separated) to enable those suites against a release
# build, e.g. on a staging/test host:
# SSRF_CONNECT_ALLOWLIST=localhost@both,127.0.0.1@both
# With the :multi_user licensing gate on, Admin → Allowed addresses adds hosts
# of its own (`Alternera.SsrfAllowlist`); they apply without a restart and can
# only add to this list, never remove from it.
if env = System.get_env("SSRF_CONNECT_ALLOWLIST") do
  allowlist = env |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
  config :alternera, ssrf_connect_allowlist: allowlist
end

# Operator dashboards (LiveDashboard, Oban Web). Routes require an
# is_super_admin user on any tier; these flags are runtime kill switches
# (404 when off). Defaults: on in dev (dev.exs), off elsewhere (config.exs).
if env = System.get_env("LIVE_DASHBOARD_ENABLED") do
  config :alternera, live_dashboard_enabled: env == "true"
end

if env = System.get_env("OBAN_DASHBOARD_ENABLED") do
  config :alternera, oban_dashboard_enabled: env == "true"
end

# HTTP exchange recording through the ExchangeBuffer (on by default). Setting
# this to false makes HttpExchangeRecorder insert each exchange inline instead
# — a kill switch for the buffer that needs no rebuild.
if env = System.get_env("EXCHANGE_BUFFER_ENABLED") do
  config :alternera, exchange_buffer_enabled: env == "true"
end

# The same switch for the connection rows (ConnectionBuffer, on by default).
if env = System.get_env("CONNECTION_BUFFER_ENABLED") do
  config :alternera, connection_buffer_enabled: env == "true"
end

# EXCHANGE_BUFFER_BATCH_SIZE: Most exchanges one insert saves (default 500).
# At most 800: a statement takes 65,535 parameters, and a row binds up to one
# for each column of http_exchanges.
case env_int_min.("EXCHANGE_BUFFER_BATCH_SIZE", 1) do
  nil ->
    :ok

  size when size <= 800 ->
    config :alternera, exchange_buffer: [flush_batch_size: size]

  size ->
    raise ArgumentError, "expected EXCHANGE_BUFFER_BATCH_SIZE to be at most 800, got: #{size}"
end

# Pipeline executions through Pipelines.ExecutionBuffer (on by default);
# false writes each exchange's executions from a task of their own.
if env = System.get_env("PIPELINE_EXECUTION_BUFFER_ENABLED") do
  config :alternera, pipeline_execution_buffer_enabled: env == "true"
end

# The plugin packages' installation settings (Camel and Command hosts, the
# WebAssembly runtime's limits and cache, ...): the YAML file
# ALTERNERA_PLUGINS_CONFIG names (in dev, config/plugins.yaml when it exists),
# with the ALTERNERA_WASM_* variables laid over it, each section checked
# against its package's installation_schema/0. Anything wrong stops the boot
# here, every problem listed (Alternera.Plugins.InstallationSettings). The
# file and the variables are not applied under test, where a dev shell's must
# not leak in;
# a secret may be a literal only in dev.
plugins_config =
  Alternera.Plugins.InstallationSettings.path(
    config_env(),
    Path.expand("plugins.yaml", __DIR__)
  )

case Alternera.Plugins.InstallationSettings.load(
       path: plugins_config,
       env_layer: config_env() != :test,
       literal_secrets: config_env() == :dev
     ) do
  {:ok, loaded} ->
    for {app, values} <- loaded.config, do: config(app, values)
    config :alternera, installation_settings: loaded.report, plugin_pins: loaded.pins

  {:error, problems} ->
    raise "The plugins' installation settings#{if plugins_config, do: " (#{plugins_config})"} " <>
            "are wrong:\n  " <> Enum.join(problems, "\n  ")
end

# Web sign-in throttle (Accounts.SignInThrottle; on by default). "false" turns
# off both the per-address and per-account limits, for installations that
# rate-limit sign-in in front of the app. Not applied under test, where
# config/test.exs keeps it off and a dev-server shell's value must not leak in.
if config_env() != :test do
  if env = System.get_env("SIGN_IN_THROTTLE_ENABLED") do
    config :alternera, :sign_in_throttle, enabled: env != "false"
  end
end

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
  existing = Application.get_env(:alternera, :features, %{})
  config :alternera, features: Map.merge(existing, feature_overrides)
end

# Test mode exposes test API endpoints (/api/test/*)
# Override compile-time default at runtime via environment variable
if env = System.get_env("TEST_MODE_ENABLED") do
  config :alternera, test_mode_enabled: env == "true"
end

# Observatory runner bundle root (027). In a release the Dockerfile bakes the
# pre-built test-suite runner at /app/runner; a dev checkout leaves this unset
# and Observatory.runner_root/0 falls back to the working directory (the source
# tree IS the runner there). RELEASE_NAME is set by the release start scripts.
if runner_root =
     System.get_env("OBSERVATORY_RUNNER_ROOT") ||
       (System.get_env("RELEASE_NAME") && "/app/runner") do
  config :alternera, observatory_runner_root: runner_root
end

# The time zone the morning summary to people goes at 07:00 in, on working
# days (Landscape.PersonMail). An unknown zone fails boot.
if mail_time_zone = System.get_env("ALTERNERA_MAIL_TIME_ZONE") do
  case DateTime.now(mail_time_zone, Tz.TimeZoneDatabase) do
    {:ok, _} ->
      config :alternera, :mail_time_zone, mail_time_zone

    {:error, reason} ->
      raise ArgumentError,
            "invalid ALTERNERA_MAIL_TIME_ZONE #{inspect(mail_time_zone)}: #{inspect(reason)}"
  end
end

# Oban cron schedule. Lives here (not config.exs) so entries can be overridden
# by env vars at boot in releases — compile-time cron env vars never worked
# there (see the Observatory 027 migration note). The rest of the Oban config
# (repo, queues, Met/Pruner plugins) stays in config.exs; the Config merge
# adds the Cron plugin alongside them. Skipped in test, which runs Oban with
# `plugins: false` (config/test.exs).
if config_env() != :test do
  # Test staleness scheduled scan: an hourly tick. The tick is deliberately
  # frequent — the per-tenant `staleness_check_interval_hours` setting is the
  # real cadence knob (tests checked more recently than that are skipped), so
  # the cron just sets the resolution. The scheduled scan is PRO-only; the
  # fan-out no-ops on free installs (manual "Check Staleness" still works —
  # see TestStalenessChecker).
  # TEST_STALENESS_CRON overrides the schedule; invalid expressions fail boot.
  test_staleness_cron =
    case System.get_env("TEST_STALENESS_CRON") do
      nil ->
        "0 * * * *"

      cron ->
        case Crontab.CronExpression.Parser.parse(cron) do
          {:ok, _expression} ->
            cron

          {:error, reason} ->
            raise ArgumentError,
                  "invalid TEST_STALENESS_CRON #{inspect(cron)}: #{inspect(reason)}"
        end
    end

  # Tenant recipes are re-checked nightly: a plugin changes only with a
  # deploy, and a stale recipe leaves the search until it passes again.
  # RECIPE_STALENESS_CRON overrides the schedule; invalid expressions fail boot.
  recipe_staleness_cron =
    case System.get_env("RECIPE_STALENESS_CRON") do
      nil ->
        "23 3 * * *"

      cron ->
        case Crontab.CronExpression.Parser.parse(cron) do
          {:ok, _expression} ->
            cron

          {:error, reason} ->
            raise ArgumentError,
                  "invalid RECIPE_STALENESS_CRON #{inspect(cron)}: #{inspect(reason)}"
        end
    end

  config :alternera, Oban,
    plugins: [
      {Oban.Plugins.Cron,
       crontab: [
         # Run data cleanup every hour (websocket, pipeline executions, etc. - NOT http_exchanges)
         {"0 * * * *", Alternera.Workers.DataCleanupWorker},
         # Run partition maintenance every 3 hours (creates future partitions, moves misrouted rows)
         {"0 */3 * * *", Alternera.Workers.PartitionMaintenanceWorker},
         # Run partition cleanup every 3 hours (drops expired partitions based on http_exchanges_retention)
         {"0 */3 * * *", Alternera.Workers.PartitionCleanupWorker},
         # ... and every hour for the tenants whose partitions are an hour long
         {"0 * * * *", Alternera.Workers.PartitionCleanupWorker,
          args: %{partition_interval: "hour"}},
         {test_staleness_cron, Alternera.Workers.TestStalenessChecker},
         {recipe_staleness_cron, Alternera.Workers.RecipeStalenessChecker},
         # Check for scheduled probe tests every minute
         {"* * * * *", Alternera.Workers.ProbeScheduler},
         # Check for scheduled scenarios every minute
         {"* * * * *", Alternera.Workers.ScenarioScheduler},
         # Check for scheduled pipeline tests every minute (spec 067)
         {"* * * * *", Alternera.Workers.PipelineTestScheduler},
         # Read the git branches of the environments that run here, on each
         # tenant's poll interval, and import a new release as ready (step 5d)
         {"* * * * *", Alternera.Pipelines.EnvironmentGitPoll},
         # Check certificate expiry every 4 hours
         {"0 */4 * * *", Alternera.Workers.CertificateExpiryChecker},
         # Warn before an API key expires (30/7-day thresholds). An expired key
         # fails closed with a bare 401 — see the worker moduledoc.
         {"0 */4 * * *", Alternera.Workers.ApiKeyExpiryChecker},
         # Licence key standing (expiring / grace / expired / rejected) as one
         # installation-wide notification; resolves itself when the key is fine.
         {"0 */4 * * *", Alternera.Workers.LicenseExpiryChecker},
         # Mozilla's root list against the managed trust list, on the interval
         # the operator picked (off by default, licensed); a no-op otherwise.
         {"23 3 * * *", Alternera.Workers.TrustedRootsUpdateChecker},
         # Close connection/session rows owned by dead instances every minute
         # (multi-instance orphan cleanup; no-op on a single-instance deploy)
         {"* * * * *", Alternera.Workers.OrphanSweepWorker},
         # Passthrough stats hourly/daily rollups + 30-day cleanup (runs once
         # cluster-wide; replaced the per-node PassthroughStatsAggregator)
         {"0 * * * *", Alternera.Workers.PassthroughStatsWorker},
         # Observatory scheduling (027): test schedules live in the DB and are
         # evaluated by the minutely ScheduleWorker tick; the workers no-op
         # when the :observatory_enabled feature flag is off.
         {"* * * * *", Alternera.Observatory.ScheduleWorker},
         {"*/5 * * * *", Alternera.Observatory.StuckRunCleanupWorker},
         # Run the node's own health check and raise operator notifications for
         # whatever is down or degraded — /health only reports when asked.
         {"*/5 * * * *", Alternera.Workers.HealthCheckWorker},
         # Tell a tenant that comes near a limit on what it stores, and the
         # operators when the body storage disk is almost full.
         {"*/15 * * * *", Alternera.Workers.StorageLimitChecker},
         # The morning summary and reminders to people (PersonMail): hourly,
         # so that the mail time zone decides when 07:00 is.
         {"0 * * * *", Alternera.Workers.MorningMailWorker},
         # Coming changes of requests become versions on their day, and their
         # builders get a task ahead of it (Intakes.Versions).
         {"5 * * * *", Alternera.Workers.ComingChangesWorker},
         # Remove resource-package records whose tenant is gone (spec 069): the
         # resource repo may be another database, so no FK cascades them.
         {"41 2 * * *", Alternera.Resources.TenantSweeper}
       ]}
    ]
end

# Proxy server configuration (client -> proxy)
# Only set when environment variables are explicitly provided.
# Defaults are in config.exs under :proxy_defaults.
#
# Environment variables:
# ALTERNERA_PROXY_PORT: The port the proxy listens on
# ALTERNERA_ACCEPT_WORKERS: Number of concurrent accept workers
# ALTERNERA_MAX_PENDING_HANDSHAKES: Max concurrent connections in handshake phase
# ALTERNERA_MAX_TOTAL_CONNECTIONS: Max total connections across all tenants
# ALTERNERA_SHUTDOWN_DRAIN_SECONDS: How long graceful shutdown waits for
#   in-flight connections to finish before force-killing them. MUST be less than
#   the container orchestrator's graceful-stop window (Docker stopGracePeriod,
#   Kubernetes terminationGracePeriodSeconds) minus 5 seconds.
# ALTERNERA_SHUTDOWN_DRAIN_HOLD_SECONDS: How long SIGTERM holds BEFORE the
#   supervision tree comes down, with the node marked draining and Phoenix still
#   serving, so a load balancer polling GET /up sees the 503 and stops sending
#   new connections. Runs before the drain above, so the orchestrator's
#   graceful-stop window must exceed hold + drain + 5 seconds. Default 0 (no
#   hold) — only set it behind a load balancer that health-checks /up.
proxy_overrides =
  [
    if(val = env_int.("ALTERNERA_PROXY_PORT"), do: {:port, val}),
    if(val = env_int.("ALTERNERA_ACCEPT_WORKERS"),
      do: {:accept_workers, val}
    ),
    if(val = env_int.("ALTERNERA_MAX_PENDING_HANDSHAKES"),
      do: {:max_pending_handshakes, val}
    ),
    if(val = env_int.("ALTERNERA_MAX_TOTAL_CONNECTIONS"),
      do: {:max_total_connections, val}
    ),
    if(val = env_int.("ALTERNERA_SHUTDOWN_DRAIN_SECONDS"),
      do: {:shutdown_drain_seconds, val}
    ),
    if(val = env_int.("ALTERNERA_SHUTDOWN_DRAIN_HOLD_SECONDS"),
      do: {:shutdown_drain_hold_seconds, val}
    ),
    # Security hardening settings
    if(val = env_int.("ALTERNERA_MAX_CONNECTIONS_PER_IP"),
      do: {:max_connections_per_ip, val}
    ),
    if(val = env_int.("ALTERNERA_MAX_HEADER_COUNT"),
      do: {:max_header_count, val}
    ),
    if(val = env_int.("ALTERNERA_MAX_HEADER_SIZE_BYTES"),
      do: {:max_header_size_bytes, val}
    ),
    if(val = env_int.("ALTERNERA_FAILED_AUTH_MAX_ATTEMPTS"),
      do: {:failed_auth_max_attempts, val}
    ),
    if(val = env_int.("ALTERNERA_FAILED_AUTH_BLOCK_DURATION_MS"),
      do: {:failed_auth_block_duration_ms, val}
    ),
    if(val = env_int.("ALTERNERA_FAILED_AUTH_CLEANUP_INTERVAL_MS"),
      do: {:failed_auth_cleanup_interval_ms, val}
    )
  ]
  |> Enum.reject(&is_nil/1)

if proxy_overrides != [], do: config(:alternera, :proxy, proxy_overrides)

# Reverse-proxy ingress overrides (feature 026).
# Defaults live in config.exs under :reverse_proxy; only explicitly set env
# vars override them.
reverse_proxy_overrides =
  [
    # The REVERSE_PROXY_* names without the ALTERNERA_ prefix are the old
    # ones, still read when the new one is unset so that an installation that
    # sets them keeps its reverse listeners after the rename.
    if(
      val =
        System.get_env("ALTERNERA_REVERSE_PROXY_ENABLED") ||
          System.get_env("REVERSE_PROXY_ENABLED"),
      do: {:enabled, val == "true"}
    ),
    if(
      val =
        env_int.("ALTERNERA_REVERSE_PROXY_TLS_PORT") || env_int.("REVERSE_PROXY_TLS_PORT"),
      do: {:tls_port, val}
    ),
    if(
      val =
        env_int.("ALTERNERA_REVERSE_PROXY_HTTP_PORT") || env_int.("REVERSE_PROXY_HTTP_PORT"),
      do: {:http_port, val}
    ),
    if(
      val =
        env_int.("ALTERNERA_REVERSE_PROXY_ACCEPT_WORKERS") ||
          env_int.("REVERSE_PROXY_ACCEPT_WORKERS"),
      do: {:accept_workers, val}
    ),
    case System.get_env("ALTERNERA_REVERSE_PROXY_SESSION_RESUMPTION") do
      nil ->
        nil

      "true" ->
        {:session_resumption, true}

      "false" ->
        {:session_resumption, false}

      other ->
        raise "ALTERNERA_REVERSE_PROXY_SESSION_RESUMPTION must be \"true\" or \"false\", got: #{inspect(other)}"
    end,
    # Apart from PROXY_PROTOCOL_ENABLED, the forward port's: the header is
    # believed from whoever sends it, so each door is the operator's choice.
    case System.get_env("ALTERNERA_REVERSE_PROXY_PROXY_PROTOCOL") do
      nil ->
        nil

      "true" ->
        {:proxy_protocol, true}

      "false" ->
        {:proxy_protocol, false}

      other ->
        raise "ALTERNERA_REVERSE_PROXY_PROXY_PROTOCOL must be \"true\" or \"false\", got: #{inspect(other)}"
    end
  ]
  |> Enum.reject(&is_nil/1)

if reverse_proxy_overrides != [],
  do: config(:alternera, :reverse_proxy, reverse_proxy_overrides)

# Secure forward-proxy ingress overrides (feature 029).
# Defaults live in config.exs under :secure_ingress; only explicitly set env
# vars override them.
secure_ingress_overrides =
  [
    case System.get_env("SECURE_INGRESS_PLAINTEXT") do
      nil ->
        nil

      "deny" ->
        {:plaintext, :deny}

      "allow" ->
        {:plaintext, :allow}

      other ->
        raise "SECURE_INGRESS_PLAINTEXT must be \"allow\" or \"deny\", got: #{inspect(other)}"
    end,
    # An EMPTY value is "unset" — `.env`/compose templates commonly leave the
    # variable present but blank, and "" as a certfile would refuse TLS.
    if((val = System.get_env("SECURE_INGRESS_CERTFILE")) not in [nil, ""], do: {:certfile, val}),
    if((val = System.get_env("SECURE_INGRESS_KEYFILE")) not in [nil, ""], do: {:keyfile, val}),
    case System.get_env("SECURE_INGRESS_SESSION_RESUMPTION") do
      nil ->
        nil

      "true" ->
        {:session_resumption, true}

      "false" ->
        {:session_resumption, false}

      other ->
        raise "SECURE_INGRESS_SESSION_RESUMPTION must be \"true\" or \"false\", " <>
                "got: #{inspect(other)}"
    end,
    case System.get_env("SECURE_INGRESS_HOSTNAMES") do
      nil ->
        nil

      val ->
        {:hostnames,
         val |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))}
    end
  ]
  |> Enum.reject(&is_nil/1)

if secure_ingress_overrides != [],
  do: config(:alternera, :secure_ingress, secure_ingress_overrides)

# Inbound timeouts (client -> proxy) in milliseconds
# Only set when environment variables are explicitly provided.
#
# Environment variables:
# ALTERNERA_INBOUND_INITIAL_REQUEST_TIMEOUT_MS: Wait for client to send first bytes
# ALTERNERA_INBOUND_HEADERS_TIMEOUT_MS: Wait for client to send all headers
# ALTERNERA_INBOUND_BODY_TIMEOUT_MS: Wait for client to send full body
# ALTERNERA_INBOUND_TUNNEL_IDLE_TIMEOUT_MS: CONNECT tunnel idle timeout
# ALTERNERA_INBOUND_HTTP2_MAX_CONCURRENT_STREAMS: HTTP/2 max concurrent streams
# ALTERNERA_INBOUND_BODY_MIN_RATE_BYTES_PER_SEC: Request-body rate floor (0 disables)
inbound_overrides =
  [
    if(val = env_int.("ALTERNERA_INBOUND_INITIAL_REQUEST_TIMEOUT_MS"),
      do: {:initial_request_timeout_ms, val}
    ),
    if(val = env_int.("ALTERNERA_INBOUND_HEADERS_TIMEOUT_MS"),
      do: {:headers_timeout_ms, val}
    ),
    if(val = env_int.("ALTERNERA_INBOUND_BODY_TIMEOUT_MS"),
      do: {:body_timeout_ms, val}
    ),
    if(val = env_int.("ALTERNERA_INBOUND_SEND_TIMEOUT_MS"),
      do: {:send_timeout_ms, val}
    ),
    if(val = env_int.("ALTERNERA_INBOUND_TUNNEL_IDLE_TIMEOUT_MS"),
      do: {:tunnel_idle_timeout_ms, val}
    ),
    if(val = env_int.("ALTERNERA_INBOUND_HTTP2_MAX_CONCURRENT_STREAMS"),
      do: {:http2_max_concurrent_streams, val}
    ),
    if(val = env_int.("ALTERNERA_INBOUND_HTTP2_INITIAL_MAX_CONCURRENT_STREAMS"),
      do: {:http2_initial_max_concurrent_streams, val}
    ),
    if(val = env_int.("ALTERNERA_INBOUND_BODY_MIN_RATE_BYTES_PER_SEC"),
      do: {:body_min_rate_bytes_per_sec, val}
    )
  ]
  |> Enum.reject(&is_nil/1)

if inbound_overrides != [], do: config(:alternera, :inbound, inbound_overrides)

# Outbound settings (proxy -> upstream/backend servers)
# Only set when environment variables are explicitly provided.
#
# Environment variables:
# ALTERNERA_OUTBOUND_HTTP1_POOL_TIMEOUT_MS: Timeout to acquire connection from pool
# ALTERNERA_OUTBOUND_HTTP1_IDLE_TIMEOUT_MS: HTTP/1.1 idle connection timeout
# ALTERNERA_OUTBOUND_HTTP1_READ_BUFFER_BYTES: Most one read off an upstream HTTP/1.1
#   socket delivers (default 65536, at least 1460)
# ALTERNERA_OUTBOUND_HTTP2_MAX_CONCURRENT_STREAMS_FALLBACK: Fallback if server doesn't advertise
# ALTERNERA_OUTBOUND_HTTP2_MAX_CONNECTIONS_PER_HOST: Max HTTP/2 connections per host
# ALTERNERA_OUTBOUND_HTTP2_BUSY_THRESHOLD: Threshold (0.0-1.0) for busy connection
# ALTERNERA_OUTBOUND_HTTP2_IDLE_TIMEOUT_MS: Idle close for an upstream HTTP/2 connection
# ALTERNERA_OUTBOUND_RESPONSE_TIMEOUT_MS: Wait for upstream server to respond
# ALTERNERA_OUTBOUND_TUNNEL_READ_BUFFER_BYTES: Most one read off a passthrough
#   tunnel's upstream socket takes (default 65536, at least 1460)
outbound_overrides =
  [
    # The least a tenant's own `http1_pool_timeout_ms` may be: this value is
    # the checkout wait of every tenant that sets none.
    if(val = env_int_min.("ALTERNERA_OUTBOUND_HTTP1_POOL_TIMEOUT_MS", 100),
      do: {:http1_pool_timeout_ms, val}
    ),
    if(val = env_int.("ALTERNERA_OUTBOUND_HTTP1_IDLE_TIMEOUT_MS"),
      do: {:http1_idle_timeout_ms, val}
    ),
    if(val = env_int_min.("ALTERNERA_OUTBOUND_HTTP1_READ_BUFFER_BYTES", 1_460),
      do: {:http1_read_buffer_bytes, val}
    ),
    if(val = env_int.("ALTERNERA_OUTBOUND_HTTP2_MAX_CONCURRENT_STREAMS_FALLBACK"),
      do: {:http2_max_concurrent_streams_fallback, val}
    ),
    if(val = env_int.("ALTERNERA_OUTBOUND_HTTP2_MAX_CONNECTIONS_PER_HOST"),
      do: {:http2_max_connections_per_host, val}
    ),
    if(val = env_float.("ALTERNERA_OUTBOUND_HTTP2_BUSY_THRESHOLD"),
      do: {:http2_busy_threshold, val}
    ),
    if(val = env_int.("ALTERNERA_OUTBOUND_HTTP2_IDLE_TIMEOUT_MS"),
      do: {:http2_idle_timeout_ms, val}
    ),
    if(val = env_int_min.("ALTERNERA_OUTBOUND_TUNNEL_READ_BUFFER_BYTES", 1_460),
      do: {:tunnel_read_buffer_bytes, val}
    ),
    # Support both old and new env var names for backward compatibility.
    # env_int returns nil when unset, so || chains to the fallback var.
    if(
      val =
        env_int.("ALTERNERA_OUTBOUND_READ_TIMEOUT_MS") ||
          env_int.("ALTERNERA_OUTBOUND_RESPONSE_TIMEOUT_MS"),
      do: {:read_timeout_ms, val}
    )
  ]
  |> Enum.reject(&is_nil/1)

if outbound_overrides != [], do: config(:alternera, :outbound, outbound_overrides)

# Body storage thresholds
# Override the default inline/max body size limits
#
# NOTE: The sections above (:proxy, :inbound, :outbound) use `config/3` which
# REPLACES the entire key — this works because `proxy_setting/2` in Defaults
# falls through both `:proxy` (env overrides) and `:proxy_defaults` (config.exs).
# The sections below merge INTO :proxy_defaults directly via Keyword.merge,
# because their keys live in :proxy_defaults and aren't read via proxy_setting/2.
body_storage_overrides =
  [
    if(val = env_int.("ALTERNERA_BODY_INLINE_THRESHOLD_BYTES"),
      do: {:body_inline_threshold_bytes, val}
    ),
    if(val = env_int.("ALTERNERA_BODY_MAX_SIZE_BYTES"),
      do: {:body_max_size_bytes, val}
    ),
    if(val = env_int.("ALTERNERA_WEBSOCKET_MAX_BODY_SIZE_BYTES"),
      do: {:websocket_max_body_size_bytes, val}
    ),
    if(val = env_int.("ALTERNERA_WEBSOCKET_MAX_IN_MEMORY_SESSIONS"),
      do: {:websocket_max_in_memory_sessions, val}
    ),
    if(val = env_int.("ALTERNERA_HELD_MEMORY_BUDGET_BYTES"),
      do: {:held_memory_budget_bytes, val}
    ),
    if(val = env_int.("ALTERNERA_HELD_MEMORY_CLAIM_WAIT_MS"),
      do: {:held_memory_claim_wait_ms, val}
    ),
    if(val = env_int.("ALTERNERA_HELD_MEMORY_CLAIM_QUEUE_MAX"),
      do: {:held_memory_claim_queue_max, val}
    ),
    if(val = env_int.("ALTERNERA_HELD_BODY_MAX_BYTES"),
      do: {:held_body_max_bytes, val}
    ),
    if(val = env_int.("ALTERNERA_HELD_DISK_BUDGET_BYTES"),
      do: {:held_disk_budget_bytes, val}
    )
  ]
  |> Enum.reject(&is_nil/1)

if body_storage_overrides != [] do
  existing = Application.get_env(:alternera, :proxy_defaults, [])
  config :alternera, :proxy_defaults, Keyword.merge(existing, body_storage_overrides)
end

# What a tenant may store and the disk space to keep free
# (`Alternera.StorageLimits`); 0 is no limit.
storage_limit_overrides =
  for {env_var, key} <- [
        {"ALTERNERA_STORAGE_RECORDED_FILES_MAX_BYTES", :recorded_files_max_bytes},
        {"ALTERNERA_STORAGE_DOCUMENTS_MAX_BYTES", :documents_max_bytes},
        {"ALTERNERA_STORAGE_SIMULATION_COPIES_MAX_BYTES", :simulation_copies_max_bytes},
        {"ALTERNERA_STORAGE_DOCUMENTS_PER_SUBJECT", :documents_per_subject},
        {"ALTERNERA_STORAGE_MIN_FREE_DISK_BYTES", :min_free_disk_bytes}
      ],
      val = env_int_min.(env_var, 0),
      do: {key, val}

if storage_limit_overrides != [] do
  config :alternera, :storage_limits, storage_limit_overrides
end

# Cache TTL overrides
cache_ttl_overrides =
  [
    if(val = env_int.("ALTERNERA_AUTH_CACHE_TTL_MS"),
      do: {:auth_cache_ttl_ms, val}
    ),
    if(val = env_int.("ALTERNERA_API_KEY_CACHE_TTL_MS"),
      do: {:api_key_cache_ttl_ms, val}
    ),
    if(val = env_int.("ALTERNERA_CLIENT_API_KEY_CACHE_TTL_MS"),
      do: {:client_api_key_cache_ttl_ms, val}
    ),
    if(val = env_int.("ALTERNERA_CLIENT_JWKS_CACHE_TTL_MS"),
      do: {:client_jwks_cache_ttl_ms, val}
    ),
    if(val = env_int.("ALTERNERA_CLIENT_JWKS_MAX_STALE_MS"),
      do: {:client_jwks_max_stale_ms, val}
    ),
    if(val = env_int.("ALTERNERA_SETTINGS_REFRESH_MS"),
      do: {:settings_refresh_ms, val}
    )
  ]
  |> Enum.reject(&is_nil/1)

if cache_ttl_overrides != [] do
  existing = Application.get_env(:alternera, :cache_ttls, [])
  config :alternera, :cache_ttls, Keyword.merge(existing, cache_ttl_overrides)
end

# PostgreSQL statement_timeout for SearchRepo (ms, default 30_000). Instance-wide
# because the search pool is shared by every tenant: it bounds how long one
# search holds one of SEARCH_POOL_SIZE connections. The client-side search
# timeouts and watchdogs derive from it (SearchRepo.query_timeout_ms/0).
if val = env_int.("SEARCH_STATEMENT_TIMEOUT_MS") do
  if val < 1_000 do
    raise ArgumentError, "expected SEARCH_STATEMENT_TIMEOUT_MS to be at least 1000, got: #{val}"
  end

  config :alternera, Alternera.SearchRepo, statement_timeout_ms: val
end

# Monitoring overrides
monitoring_overrides =
  [
    if(val = env_int.("ALTERNERA_SOCKET_WARNING_THRESHOLD"),
      do: {:socket_warning_threshold, val}
    ),
    if(val = env_int.("ALTERNERA_SOCKET_CRITICAL_THRESHOLD"),
      do: {:socket_critical_threshold, val}
    ),
    if(val = env_int.("ALTERNERA_SOCKET_SUSTAINED_SAMPLES"),
      do: {:socket_sustained_samples, val}
    ),
    if(val = System.get_env("ALTERNERA_SOCKET_MONITOR_NOTIFICATIONS"),
      do: {:socket_monitor_notifications, String.downcase(val) in ["true", "1", "yes"]}
    ),
    if(val = env_int.("ALTERNERA_CONNECTION_IDLE_TIMEOUT_S"),
      do: {:connection_idle_timeout_s, val}
    ),
    if(val = env_int.("ALTERNERA_STATS_FLUSH_INTERVAL_MS"),
      do: {:stats_flush_interval_ms, val}
    )
  ]
  |> Enum.reject(&is_nil/1)

if monitoring_overrides != [] do
  existing = Application.get_env(:alternera, :monitoring, [])
  config :alternera, :monitoring, Keyword.merge(existing, monitoring_overrides)
end

# Partition-based retention configuration
# Controls how long data is kept before cleanup.
# Unit depends on tenant's partition_interval: hours, days, weeks, or months.
retention_default = env_int_or.("RETENTION_DEFAULT_WEEKS", 4)

config :alternera, :retention,
  # Weekly retention (used when partition_interval is :week).
  # min 0 = "keep forever" (automatic time-based cleanup disabled).
  min_weeks: env_int_or.("RETENTION_MIN_WEEKS", 0),
  max_weeks: env_int_or.("RETENTION_MAX_WEEKS", 12),
  default_weeks: retention_default,
  websocket_default_weeks: env_int_or.("WEBSOCKET_RETENTION_DEFAULT_WEEKS", retention_default),
  pipeline_executions_default_weeks:
    env_int_or.("PIPELINE_EXECUTIONS_RETENTION_DEFAULT_WEEKS", retention_default),
  test_executions_default_weeks:
    env_int_or.("TEST_EXECUTIONS_RETENTION_DEFAULT_WEEKS", retention_default),
  passthrough_stats_default_weeks:
    env_int_or.("PASSTHROUGH_STATS_RETENTION_DEFAULT_WEEKS", retention_default),
  certificate_errors_default_weeks:
    env_int_or.("CERTIFICATE_ERRORS_RETENTION_DEFAULT_WEEKS", retention_default),
  performance_metrics_default_weeks:
    env_int_or.("PERFORMANCE_METRICS_RETENTION_DEFAULT_WEEKS", retention_default),
  # Hourly retention (used when partition_interval is :hour)
  min_hours: env_int_or.("RETENTION_MIN_HOURS", 0),
  max_hours: env_int_or.("RETENTION_MAX_HOURS", 336),
  default_hours: env_int_or.("RETENTION_DEFAULT_HOURS", 168),
  # Daily retention (used when partition_interval is :day)
  min_days: env_int_or.("RETENTION_MIN_DAYS", 0),
  max_days: env_int_or.("RETENTION_MAX_DAYS", 365),
  default_days: env_int_or.("RETENTION_DEFAULT_DAYS", 30),
  # Monthly retention (used when partition_interval is :month)
  min_months: env_int_or.("RETENTION_MIN_MONTHS", 0),
  max_months: env_int_or.("RETENTION_MAX_MONTHS", 24),
  default_months: env_int_or.("RETENTION_DEFAULT_MONTHS", 1)

# Log rotation configuration from environment variables
# These override the defaults set in config.exs
log_rotation_enabled = System.get_env("LOG_ROTATION_ENABLED", "true") == "true"
log_dir = System.get_env("LOG_DIR") || "logs"

if log_rotation_enabled do
  config :alternera, :log_rotation,
    enabled: true,
    log_dir: log_dir,
    debug: [
      filename: "debug.log",
      # Default 50MB, override with LOG_DEBUG_MAX_BYTES (in bytes)
      max_no_bytes: env_int_or.("LOG_DEBUG_MAX_BYTES", 52_428_800),
      # Default 3 files, override with LOG_DEBUG_MAX_FILES
      max_no_files: env_int_or.("LOG_DEBUG_MAX_FILES", 3),
      compress_on_rotate: true
    ],
    info: [
      filename: "alternera.log",
      # Default 50MB, override with LOG_INFO_MAX_BYTES (in bytes)
      max_no_bytes: env_int_or.("LOG_INFO_MAX_BYTES", 52_428_800),
      # Default 5 files, override with LOG_INFO_MAX_FILES
      max_no_files: env_int_or.("LOG_INFO_MAX_FILES", 5),
      compress_on_rotate: true
    ],
    error: [
      filename: "error.log",
      # Default 10MB, override with LOG_ERROR_MAX_BYTES (in bytes)
      max_no_bytes: env_int_or.("LOG_ERROR_MAX_BYTES", 10_485_760),
      # Default 10 files, override with LOG_ERROR_MAX_FILES
      max_no_files: env_int_or.("LOG_ERROR_MAX_FILES", 10),
      compress_on_rotate: true
    ]
else
  config :alternera, :log_rotation, enabled: false
end

# Dev/test database and port overrides from environment variables
# In dev.exs these are read at compile time, so Docker .env values
# are not picked up on restart. This block applies them at runtime.
if config_env() in [:dev, :test] do
  # A test partition (`mix test --partitions`) gets a database of its own.
  # Set here, not in config/test.exs: compile-time config that differs from
  # the build's makes Mix recompile the whole app.
  database =
    System.get_env("DB_NAME") ||
      if config_env() == :test,
        do: "alternera_test#{System.get_env("MIX_TEST_PARTITION")}"

  db_overrides =
    [
      if(env = System.get_env("DB_USER"), do: {:username, env}),
      if(env = System.get_env("DB_PASSWORD"), do: {:password, env}),
      if(env = System.get_env("DB_HOST"), do: {:hostname, env}),
      if(database, do: {:database, database}),
      if(val = env_int.("DB_PORT"), do: {:port, val})
    ]
    |> Enum.reject(&is_nil/1)

  if db_overrides != [] do
    # Merge into existing config (config/3 replaces, so we must merge manually)
    for repo <- [
          Alternera.Repo,
          Alternera.TrafficRepo,
          Alternera.ObanRepo,
          Alternera.SearchRepo
        ] do
      existing = Application.get_env(:alternera, repo, [])
      config :alternera, repo, Keyword.merge(existing, db_overrides)
    end

    resource_repo = Application.get_env(:alternera_resource_sdk, Alternera.Resource.Repo, [])

    config :alternera_resource_sdk,
           Alternera.Resource.Repo,
           Keyword.merge(resource_repo, db_overrides)
  end

  if val = env_int.("PORT") do
    config :alternera, AlterneraWeb.Endpoint, http: [ip: {0, 0, 0, 0}, port: val]
  end
end

# Dev signing secrets.
#
# These used to be literals in config/dev.exs, which in a public repository
# makes them shared secrets: every clone signs session cookies and Ash
# authentication tokens with the same key, and the dev endpoint binds
# 0.0.0.0 with `check_origin: false`, so anyone who can reach port 4000 can
# forge a signed session. Rotating the literal would not help — the
# replacement is just as public.
#
# So dev resolves them the way prod does, from the environment, and when the
# variable is unset generates its own into a gitignored file instead of
# falling back to a value in git. Cloning and running `mix phx.server` still
# works with no setup, and the key is unique per checkout. Delete
# .dev_secrets/ to roll it.
#
# Generated once and persisted, not per boot, so sessions survive a restart —
# the same reason CLOAK_KEY's dev fallback above is a fixed value. Two
# checkouts sharing the dev database get different keys, so switching between
# them means signing in again; `deploy/ha-example` needs the native server's
# key exported for that reason and its README says how.
#
# config/test.exs keeps its literals: it is not reachable over a network, and
# tests want a fixed key.

# The assistant's model API keys from the environment. When set, each replaces
# the key stored under Admin → Assistant
# (`Alternera.SystemSettings.assistant_api_key/1`), for operators who keep
# secrets out of the database. Never passed to a CLI agent's environment.
if config_env() != :test do
  config :alternera, :assistant_api_keys,
    anthropic:
      System.get_env("ASSISTANT_PROVIDER_API_KEY") ||
        System.get_env("ASSISTANT_ANTHROPIC_API_KEY"),
    openai: System.get_env("ASSISTANT_CHAT_API_KEY") || System.get_env("ASSISTANT_OPENAI_API_KEY")
end

# A placeholder from an example file (`.env.example` shipped
# `TOKEN_SIGNING_SECRET=generate_with_mix_phx_gen_secret`) is a published
# value, not a secret, and that one is exactly the 32 bytes a signing secret
# must have, so the length check passed it. Development treats one as unset
# and generates a key; production refuses to boot. The prefixes are those of
# `Alternera.Accounts.SigningSecretCheck.placeholder_prefixes/0`, restated
# because a release's config provider runs before the application's modules
# are loadable (test/alternera/accounts/signing_secret_check_test.exs holds
# the two lists together).
placeholder_secret? = fn value ->
  String.starts_with?(
    String.downcase(String.trim(value)),
    ["generate_with", "change_me", "changeme", "your_secret", "replace_me"]
  )
end

if config_env() == :dev do
  dev_secret = fn env_var, filename, bytes ->
    from_env = System.get_env(env_var) || ""
    # `cp .env.example .env` and the Docker dev stack (env_file: .env) hand
    # the placeholder over as if it were set.
    from_env = if placeholder_secret?.(from_env), do: "", else: from_env
    path = Path.join([File.cwd!(), ".dev_secrets", filename])

    stored =
      case File.read(path) do
        {:ok, contents} -> String.trim(contents)
        {:error, _} -> ""
      end

    cond do
      from_env != "" ->
        from_env

      stored != "" ->
        stored

      true ->
        generated = bytes |> :crypto.strong_rand_bytes() |> Base.encode64(padding: false)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, generated)
        File.chmod!(path, 0o600)
        generated
    end
  end

  # 48 bytes base64-encodes to the 64 characters Phoenix requires of
  # secret_key_base, which is also what `mix phx.gen.secret` emits.
  config :alternera, AlterneraWeb.Endpoint,
    secret_key_base: dev_secret.("SECRET_KEY_BASE", "secret_key_base", 48)

  config :alternera,
    token_signing_secret: dev_secret.("TOKEN_SIGNING_SECRET", "token_signing_secret", 24)
end

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  # Repo serves the dashboard and authorization reads. Raised from the
  # DBConnection defaults (50ms / 1s) so a burst waits for a free connection
  # instead of dropping the checkout — a dropped authz read used to surface
  # as "you don't have permission". Kept below TrafficRepo's: a human is
  # waiting on these.
  config :alternera, Alternera.Repo,
    url: database_url,
    pool_size: env_int_or.("POOL_SIZE", 10),
    queue_target: 1_000,
    queue_interval: 5_000,
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # TrafficRepo for high-throughput traffic inserts (synchronous_commit=off)
  # Uses same database but with async commit for faster inserts
  # Higher queue_target/interval to tolerate bursts under heavy proxy load
  config :alternera, Alternera.TrafficRepo,
    url: database_url,
    pool_size: env_int_or.("TRAFFIC_POOL_SIZE", 20),
    queue_target: 5_000,
    queue_interval: 5_000,
    socket_options: maybe_ipv6

  # SearchRepo for search queries (separate pool, higher statement_timeout)
  # Higher queue_target/interval so checkout waits for a free connection
  # instead of failing immediately when all 3 are busy with long queries.
  config :alternera, Alternera.SearchRepo,
    url: database_url,
    pool_size: env_int_or.("SEARCH_POOL_SIZE", 3),
    queue_target: 10_000,
    queue_interval: 30_000,
    socket_options: maybe_ipv6

  # The resource packages' repo (spec 069, FR-008): the main database with a
  # small pool of its own unless RESOURCE_DATABASE_URL names another; the
  # RESOURCE_* block at the end of this file applies the rest. Started only
  # when the licence includes resources and a package is configured
  # (`Alternera.Application`).
  config :alternera_resource_sdk, Alternera.Resource.Repo,
    url: database_url,
    pool_size: 5,
    queue_target: 1_000,
    queue_interval: 5_000,
    socket_options: maybe_ipv6

  # ObanRepo for background jobs (keeps Oban queries out of app metrics).
  # See config/dev.exs for why one connection is not enough: the seven queue
  # producers, Oban.Met, the Pruner and the crontab above all contend with the
  # 23 job slots' completion transactions, and a checkout dropped at the
  # default 50ms queue_target loses a cron tick outright.
  config :alternera, Alternera.ObanRepo,
    url: database_url,
    pool_size: env_int_or.("OBAN_POOL_SIZE", 10),
    queue_target: 1_000,
    queue_interval: 5_000,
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
  port = env_int_or.("PORT", 4000)

  # The address the web port binds. Unset is all interfaces, IPv4 and IPv6:
  # the HA example's instances sit on a Docker bridge, where the balancer and
  # the published ports reach them on the container's own address.
  # docker-compose.prod.yml runs on the host's network behind Caddy and sets
  # 127.0.0.1 (deploy/app.env). A literal IP only; a value that does not parse
  # stops the boot rather than falling back to every interface.
  web_bind_address =
    case System.get_env("WEB_BIND_ADDRESS") do
      nil ->
        {0, 0, 0, 0, 0, 0, 0, 0}

      address ->
        case :inet.parse_address(String.to_charlist(address)) do
          {:ok, ip} ->
            ip

          {:error, _} ->
            raise "WEB_BIND_ADDRESS must be an IPv4 or IPv6 address, got: #{inspect(address)}"
        end
    end

  # DNS clustering for distributed Elixir nodes
  # Only configure if DNS_CLUSTER_QUERY is explicitly set and not empty
  dns_query = System.get_env("DNS_CLUSTER_QUERY")

  if dns_query && dns_query != "" do
    config :alternera, :dns_cluster_query, dns_query
  else
    config :alternera, :dns_cluster_query, nil
  end

  # LiveView signing salt - should be unique per deployment
  # Generate with: :crypto.strong_rand_bytes(8) |> Base.encode64()
  live_view_signing_salt =
    System.get_env("LIVE_VIEW_SIGNING_SALT") ||
      raise """
      environment variable LIVE_VIEW_SIGNING_SALT is missing.
      You can generate one by calling: :crypto.strong_rand_bytes(8) |> Base.encode64()
      """

  config :alternera, AlterneraWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # See the documentation on https://hexdocs.pm/bandit/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: web_bind_address,
      port: port
    ],
    # force_ssl lives in config/prod.exs — it is compile-time endpoint config;
    # setting it here makes the release abort boot on validate_compile_env.
    secret_key_base: secret_key_base,
    live_view: [signing_salt: live_view_signing_salt]

  # An empty secret signs every token with a key anyone can reproduce, and so
  # does an example file's placeholder: both stop the boot. A
  # short one is reported at boot and as an installation notification
  # (`Alternera.Accounts.SigningSecretCheck`) rather than refused, so an
  # installation that runs with one is not stopped by this deploy.
  token_signing_secret =
    case System.get_env("TOKEN_SIGNING_SECRET") do
      nil ->
        raise "Missing environment variable `TOKEN_SIGNING_SECRET`!"

      secret ->
        cond do
          String.trim(secret) == "" ->
            raise "`TOKEN_SIGNING_SECRET` is empty; set it to at least 32 random bytes"

          placeholder_secret?.(secret) ->
            raise "`TOKEN_SIGNING_SECRET` is a placeholder from an example file, which " <>
                    "anyone can sign a token with; set it to at least 32 random bytes " <>
                    "(openssl rand -base64 48)"

          true ->
            secret
        end
    end

  config :alternera, token_signing_secret: token_signing_secret

  # ## SSL Support
  #
  # HTTPS/SSL is enforced in production via the `force_ssl` configuration above.
  # This ensures all HTTP requests are redirected to HTTPS and HSTS headers are set.
  #
  # If you need to add custom SSL certificates (not using a reverse proxy),
  # you can add the `https` key to your endpoint configuration:
  #
  #     config :alternera, AlterneraWeb.Endpoint,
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
  #     config :alternera, Alternera.Mailer,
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
end

# TLS to the database, in every environment but the tests, for the four
# repos on the main database (the resource packages' repo follows it unless
# RESOURCE_REPO_SSL or RESOURCE_DATABASE_URL gives it settings of its own):
#
#   DATABASE_SSL             "true" or "1": connect over TLS. The server's
#                            certificate and host name are verified against
#                            the system's CA store (Postgrex's `ssl: true`)
#   DATABASE_SSL_CACERTFILE  a CA bundle to verify against instead, for a
#                            database whose certificate a private CA signed
if config_env() != :test and System.get_env("DATABASE_SSL") in ~w(true 1) do
  database_ssl =
    case System.get_env("DATABASE_SSL_CACERTFILE") do
      nil -> true
      "" -> true
      cacertfile -> [cacertfile: cacertfile]
    end

  # config/3 deep-merges a keyword list: this adds :ssl and keeps the rest.
  for repo <- [Alternera.Repo, Alternera.TrafficRepo, Alternera.ObanRepo, Alternera.SearchRepo] do
    config :alternera, repo, ssl: database_ssl
  end

  if System.get_env("RESOURCE_DATABASE_URL") == nil do
    config :alternera_resource_sdk, Alternera.Resource.Repo, ssl: database_ssl
  end
end

# The resource packages' repo (spec 069, FR-008), in every environment but
# the tests, which route it to the main repo (config/test.exs). Without
# RESOURCE_DATABASE_URL it keeps the main database's connection settings,
# set above and in dev.exs, with a pool of its own:
#
#   RESOURCE_DATABASE_URL          another database for the resource data
#   RESOURCE_REPO_POOL_SIZE        connections, default 5
#   RESOURCE_REPO_SSL              "true" or "1": TLS to the database
#   RESOURCE_REPO_SSL_CACERTFILE   CA bundle; with it the server's certificate
#                                  and host name are verified
#   RESOURCE_REPO_QUEUE_TARGET     ms a checkout may wait, default 1000
#   RESOURCE_REPO_TIMEOUT          ms a query may run, Ecto's default 15000
if config_env() != :test do
  resource_ssl =
    cond do
      System.get_env("RESOURCE_REPO_SSL") not in ~w(true 1) ->
        nil

      cacertfile = System.get_env("RESOURCE_REPO_SSL_CACERTFILE") ->
        host =
          case System.get_env("RESOURCE_DATABASE_URL") do
            nil -> nil
            url -> URI.parse(url).host
          end

        {:ssl,
         [verify: :verify_peer, cacertfile: cacertfile] ++
           if(host, do: [server_name_indication: String.to_charlist(host)], else: [])}

      true ->
        {:ssl, true}
    end

  resource_overrides =
    [
      if(url = System.get_env("RESOURCE_DATABASE_URL"), do: {:url, url}),
      if(val = env_int.("RESOURCE_REPO_POOL_SIZE"), do: {:pool_size, val}),
      if(val = env_int.("RESOURCE_REPO_QUEUE_TARGET"), do: {:queue_target, val}),
      if(val = env_int.("RESOURCE_REPO_TIMEOUT"), do: {:timeout, val}),
      resource_ssl
    ]
    |> Enum.reject(&is_nil/1)

  if resource_overrides != [] do
    resource_repo = Application.get_env(:alternera_resource_sdk, Alternera.Resource.Repo, [])

    config :alternera_resource_sdk,
           Alternera.Resource.Repo,
           Keyword.merge(resource_repo, resource_overrides)
  end
end

# A load node (`Alternera.NodeRole`): the same program, started only to send
# the requests of simulation runs. Last in this file, so that it wins over
# the Oban settings above.
case System.get_env("ALTERNERA_NODE_ROLE") do
  role when role in [nil, "", "proxy"] ->
    :ok

  "load" ->
    config :alternera, node_role: :load
    config :alternera, pipeline_triggers_enabled: false
    config :alternera, Oban, queues: false, plugins: false

  other ->
    raise ~s(ALTERNERA_NODE_ROLE is #{inspect(other)}; it must be "proxy" or "load")
end
