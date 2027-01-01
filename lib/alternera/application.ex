defmodule Alternera.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  # The composition root: it starts the core and the web endpoint, so it is
  # the one module allowed to reference both (see `Alternera`'s boundary).
  use Boundary,
    top_level?: true,
    deps: [
      Alternera,
      AlterneraWeb,
      Alternera.{
        Alerts,
        Assistant,
        ExportImport,
        Mcp,
        Observatory,
        Pipelines,
        Plugins,
        Proxy,
        ReverseProxy,
        Search,
        SSL,
        Telemetry,
        Testing,
        Workers
      }
    ]

  use Application
  require Logger

  alias Alternera.Accounts.ClientKeyRekey
  alias Alternera.Accounts.SigningSecretCheck
  alias Alternera.Alerts.Watcher
  alias Alternera.Assistant.Availability
  alias Alternera.Logging.FileLogFormat
  alias Alternera.Mcp.SessionStore
  alias Alternera.Observatory.LiveOutput
  alias Alternera.Observatory.LocalTargetSeeder
  alias Alternera.Observatory.TestRun, as: ObservatoryTestRun
  alias Alternera.Pipelines.EnvironmentCompiles
  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.ExchangeCopyRefresh
  alias Alternera.Pipelines.Guards
  alias Alternera.Pipelines.OutsideWork
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.Store.Flight, as: StoreFlight
  alias Alternera.Pipelines.Store.Limits, as: StoreLimits
  alias Alternera.Pipelines.Store.Table, as: StoreTable
  alias Alternera.Proxy.Authenticator
  alias Alternera.Proxy.ConnectionCleanupWorker
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.Interceptors
  alias Alternera.Proxy.ProxyHelpers
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RecordingTasks
  alias Alternera.Proxy.SecureIngress
  alias Alternera.Proxy.SiteCache
  alias Alternera.Proxy.Streaming.H1Connection
  alias Alternera.Proxy.WebSocketSessionCleanup
  alias Alternera.ReservedUpstreams
  alias Alternera.Settings.Defaults
  alias Alternera.SSL.CertificateManager
  alias Alternera.SSL.CertificateVerifier
  alias Alternera.SSL.EndpointCertificateProvisioner
  alias Alternera.StreamBuffer.ClusterRelay
  alias Alternera.Telemetry.MetricsAccumulator
  alias Alternera.Telemetry.PassthroughMetrics
  alias Alternera.Telemetry.PipelinesHandler
  alias Alternera.Testing.AuthHostMatcher
  alias Alternera.Testing.TestMatcher
  alias Alternera.Testing.TestsStorage
  alias Alternera.Testing.VariableSubstitutor
  alias Alternera.TrustedProxies
  alias AlterneraWeb.Search.ResultCache

  @impl true
  def start(_type, _args) do
    maybe_enable_ssl_debug()

    # What intercepts the proxy's traffic. Before the supervision tree, whose
    # proxy children come from these hooks.
    Interceptors.load!()

    # Addresses of the HTTP-terminating proxies allowed to report a client
    # address for the web endpoint. Parsed here rather than in runtime.exs (a
    # release's config provider runs before this app's modules are loadable),
    # and before the endpoint starts, so a malformed WEB_TRUSTED_PROXIES stops
    # the boot instead of being discovered by the first request that needed it.
    TrustedProxies.configure!(Application.get_env(:alternera, :web_trusted_proxies))

    # A misconfigured plugin stops the boot instead of surfacing as an
    # uninstalled step in the first pipeline that names it.
    PluginRegistry.check_configured!()
    PluginRegistry.check_build!()

    # The same for resource packages (spec 069): a domain that is not a
    # package, a package id or resource name taken twice, a contract major
    # this proxy does not implement, or a list that differs from the build's.
    Alternera.Resources.Registry.check_configured!()
    Alternera.Resources.Registry.check_build!()

    # The node's total of step work outside the BEAM, which the runner adds
    # to from the first step on (`Pipelines.OutsideWork`).
    OutsideWork.init()

    # The Throttle and Circuit breaker gates the containers reach, one per
    # kind, from the alternera_plugin_throttle and
    # alternera_plugin_circuit_breaker packages, whose own applications run
    # their processes (`Pipelines.Guards`).
    Guards.load!()

    # The host suffixes plugins claim, before anything dials: the SSRF guard
    # refuses those names to everyone but the plugin's own calls. Two claims
    # on one name stop the boot.
    ReservedUpstreams.install(PluginRegistry.all())

    # Resolve and cache this instance's stable identity (INSTANCE_ID env var,
    # falling back to node()). Must run before anything that stamps rows with
    # it or scopes a sweep to it.
    Alternera.InstanceIdentity.init()

    # Look for the assistant's coding agent once, at boot (spec 057, R10).
    Availability.init()

    # Boot timestamp used to scope this instance's orphan cleanup: runs left
    # :running from before this boot are orphans; anything started after is
    # live. Captured before the supervision tree starts.
    boot_time = DateTime.utc_now()

    # A drain flag survives an in-VM restart; the listener we are about to
    # start is not draining.
    ProxyHelpers.reset_draining_on_boot()

    # Leaf-certificate cache table — owned here so it outlives a restart of
    # the CertificateManager, which is a child of the tree below.
    CertificateManager.init()

    # Initialize proxy authentication cache
    Authenticator.init_cache()

    # Initialize variable substitutor cache
    VariableSubstitutor.init_cache()

    # The settings of each environment a request runs in
    EnvironmentSettings.init_cache()

    # Initialize host-bound authorization profile matcher cache
    AuthHostMatcher.init_cache()

    # The upstream custom CA certificates each tenant's TLS dials verify with
    CertificateVerifier.init_cache()

    # The flag the recording buffers set while the database is away
    RecordingOutage.init()

    # Initialize test compilation status cache
    TestsStorage.init_cache()

    # Initialize test matcher no-match cache
    TestMatcher.init_no_match_cache()
    Alternera.HostPattern.init_report_counter()

    # Mask patterns the settings validation found usable (bounded)
    Alternera.MaskedSearch.init_cache()

    # Initialize pipelines cache (ETS table)
    Alternera.Pipelines.start_cache()

    # Initialize Observatory live output ETS table for streaming test output
    LiveOutput.init()

    # Initialize MCP session store ETS table
    SessionStore.init()

    # TLS connect gate slot table (pid-keyed, waiter-reclaimed) — owned here
    # so slots survive pool/translator churn and the table exists before the
    # first outbound dial.
    H1Connection.init_tls_gate()

    # Watched-streams table the StreamBuffer publishes to and every producer
    # reads — owned here so it outlives a StreamBuffer restart.
    Alternera.StreamBuffer.init_watch_table()

    # Per-request metrics table that every emitting process writes to and
    # PerformanceMetrics drains — owned here so it outlives that process.
    MetricsAccumulator.init()
    Alternera.CallCounts.init()

    # In-flight counter for the unlinked processes recording writes run on, so
    # RecordingDrainBarrier can wait for them at shutdown. Owned here for the
    # same reason as the two above: it outlives the recording island.
    RecordingTasks.init()

    # Initialize shared TTL record cache (replaces per-LiveView pdict caches)
    Alternera.RecordCache.init()

    # Pipeline store tables (spec 062) and the store-config cache, owned
    # here so the entries outlive a restart of the writers that fill them.
    StoreTable.init()
    StoreLimits.init()
    StoreFlight.init_table()
    ResultCache.init_cache()

    # Settings ETS table owned here so cached settings survive SettingsCache
    # restarts (stale-but-usable during a DB outage instead of empty)
    Alternera.SettingsCache.init_cache()

    # Reverse-proxy vhost + cert-path ETS tables owned here so cached sites
    # survive Proxy.SiteCache restarts (feature 026, same pattern)
    SiteCache.init_tables()

    # Record this application start's boot time. ConnectionCleanupWorker uses
    # it as the sweep cutoff: only connection rows inserted BEFORE this boot
    # are orphans of a previous run; rows inserted after belong to live
    # connections and must never be swept.
    ConnectionCleanupWorker.record_boot_time()

    # Setup file logging with rotation using Erlang's built-in :logger_std_h
    setup_file_logging()

    children = [
      # Core infrastructure (independent services)
      AlterneraWeb.Telemetry,
      Alternera.Repo,
      # TrafficRepo for high-throughput traffic inserts (synchronous_commit=off)
      Alternera.TrafficRepo,
      # ObanRepo for background jobs (keeps Oban queries out of app metrics)
      Alternera.ObanRepo,
      # SearchRepo for search queries (separate pool, higher statement_timeout)
      Alternera.SearchRepo,
      # Cloak vault for encrypting sensitive data (variables/secrets)
      Alternera.Vault,
      # The assistant's coding agent at the path a super admin stored, once
      # the database can be read (boot detection above could only use the
      # configuration and the PATH). One-shot.
      Supervisor.child_spec({Task, &Availability.apply_stored_path/0},
        id: :assistant_stored_path
      ),
      # Per-instance OAuth2 access-token cache for outbound SMTP (AUTH
      # XOAUTH2). No DB/PubSub dependency of its own — placed right after
      # Vault, alongside the other small infrastructure singletons, well
      # ahead of anything that could plausibly send mail during boot.
      Alternera.Email.OAuthToken,
      # Which node watches which live stream; ClusterRelay joins it.
      ClusterRelay.pg_child_spec(),
      {Phoenix.PubSub, name: Alternera.PubSub},
      # The body files each tenant has on disk and the disk's free space,
      # which every writer of a recorded body asks. Ahead of the listeners.
      Alternera.StorageUsage,
      # Mints the leaf for every intercepted CONNECT, for every tenant. Its
      # cache table is created above by `CertificateManager.init/0` and owned
      # by this process, so a restart of the manager keeps the cached leaves.
      # Placed after PubSub, which it subscribes to for other nodes' cache
      # invalidations, and ahead of everything that can ask for a leaf.
      CertificateManager,
      # Reads the stored licence key (it lives in the database, so nothing
      # before the Repo can) and takes the boot feature snapshot that later
      # supervisor inits read. Must precede every child that consults
      # `Licensing.feature_enabled_at_boot?/1` or `pro?/0` — Oban included,
      # since a job left available across a restart would otherwise run
      # its licence checks against an empty term.
      Alternera.Licensing.Loader,
      # The partitions of tenants that have one per hour, before the
      # listeners take traffic: after two days down none are left. After the
      # licence loader, which says whether hours apply. One-shot.
      Alternera.Workers.HourlyPartitionBoot,
      # The SSRF allowlist saved on Admin → Allowed addresses, snapshotted for the dial
      # path. After the licence loader, which has waited for the database,
      # and ahead of the proxy listeners, so the first dial sees it.
      Alternera.SsrfAllowlist.Loader,
      # Whether the installation prepares for its database going away
      # (Admin → Offline mode). Ahead of the recording buffers, which ask.
      Alternera.DatabaseOfflineMode.Loader,
      # The plugins turned off, for the installation and per tenant
      # (Pipelines.PluginSwitches), snapshotted ahead of the listeners so the
      # first request's steps see them.
      Alternera.Pipelines.PluginSwitches.Loader,
      # The roots upstream TLS dials trust and the certificates they refuse
      # (managed Mozilla list, blocklists). Ahead of the listeners, so the
      # first dial sees the operator's choices.
      Alternera.SSL.TrustStore.Loader,
      {Oban, Application.fetch_env!(:alternera, Oban)},
      # Its queues wait while the database is declared offline.
      Alternera.Proxy.DatabaseHealth.JobPause,
      {DNSCluster, query: Application.get_env(:alternera, :dns_cluster_query) || :ignore},
      # Registry to track LiveView pause states
      {Registry, keys: :duplicate, name: Alternera.LiveViewRegistry},
      # Editing sessions (feature 055): one process per open pipeline,
      # holding its shared working copy. Web-side and here, not under the
      # proxy or recording supervisors, so an editing crash never restarts
      # a proxy child and the reverse. After PubSub (a session subscribes
      # to its tenant's pipeline writes) and the Repo (its draft row).
      {Registry, keys: :unique, name: Alternera.Editing.SessionRegistry},
      # Review sessions (spec 060): one per tenant reviewing its failing
      # and stale tests, started under the editing sessions' supervisor.
      {Registry, keys: :unique, name: Alternera.Review.SessionRegistry},
      # One `Editing.SessionWatch` per participant process, session and tag:
      # what tells a participant its (temporary) session went down.
      {Registry, keys: :unique, name: Alternera.Editing.SessionWatchRegistry},
      # Counts each session key's crashes, so a key that keeps crashing
      # is not started again for a while (`Editing.SessionCrashes`).
      Alternera.Editing.SessionCrashes,
      Alternera.Editing.SessionSupervisor,
      Alternera.Editing.EndedDrafts,
      # Assistant conversations (spec 057): one process per active
      # conversation, owning its coding agent's turn.
      {Registry, keys: :unique, name: Alternera.Assistant.ConversationRegistry},
      Alternera.Assistant.ConversationSupervisor,
      # Task supervisor for background jobs (LiveView search/timeline queries,
      # async rule-compilation jobs from Pipelines.CompilationSupervisor)
      {Task.Supervisor, name: Alternera.TaskSupervisor},
      # The tasks a codec runs pipeline phases in
      # (`Proxy.Streaming.PhaseTask`): one or more per exchange, so they get
      # supervisors of their own, one per scheduler, picked by the calling
      # process. Under the one supervisor above every start, and every
      # task's exit signal, went through one process's signal queue, and
      # under load the schedulers spun on its lock.
      {PartitionSupervisor,
       child_spec: Task.Supervisor, name: Alternera.Proxy.Streaming.PhaseTask.Supervisors},
      # ProxyMonitor telemetry metrics
      Alternera.Telemetry.ProxyMonitorMetrics,
      # Instance liveness beacon (multi-instance orphan-sweep coordination).
      # Deliberately supervised here, NOT in the recording island: if that
      # island escalates and dies, this node must keep heartbeating or a peer
      # would declare it dead and close its live connection rows.
      Alternera.Monitoring.InstanceHeartbeat,
      # Upstream client-identity ETS cache (feature 028). Owns the table the
      # outbound dial path reads on every TLS connect; must be up before
      # Proxy.Supervisor starts accepting traffic.
      Alternera.SSL.ClientIdentityStore,
      # Inbound client-certificate registration cache (feature 029). Owns the
      # fingerprint table the secure-ingress accept path reads after every
      # client-cert TLS handshake; must be up before Proxy.Supervisor.
      Alternera.SSL.ProxyClientCertStore,
      # Trusted issuers' public keys, read by the reverse door's JWT sign-in
      # (`Proxy.JwtSignIn`); must be up before Proxy.Supervisor.
      Alternera.Proxy.JwksCache,
      # Introspection issuers' answers about bearer tokens, read by the same
      # sign-in; must be up before Proxy.Supervisor.
      Alternera.Proxy.IntrospectionCache,
      # Rewrites this node's generated endpoint certificate files when the
      # active row changes on another node. Ignored (not started) unless
      # this installation provisions its own endpoint certificate.
      {Alternera.SSL.EndpointCertificateReconciler,
       operator_certificate?: SecureIngress.configured_cert_paths() != nil},
      # Compressed mock bodies, keyed by test version and coding, so a mock
      # with a remembered content-encoding is compressed once, not per serve.
      Alternera.Testing.MockCompressionCache,
      Alternera.Testing.MockConcurrency,
      # Prepared Lua states of Script pipeline steps, one per script source.
      # Owns the public table the sandboxed call processes read and fill.
      Alternera.Plugins.Script.Cache,
      # The Script calls in flight, in a table that outlives the Reaper.
      Alternera.Plugins.Script.ReaperTable,
      # Kills a Script call process whose request went away first, or that
      # outlived its deadline.
      Alternera.Plugins.Script.Reaper,
      # Kills the process running a pipeline step that ran past its time
      # left (`docs/design/STEP_TIMEOUT_ENFORCEMENT.md`).
      Alternera.Pipelines.StepWatchdog,

      # Failed web sign-in counters (per address, per account); read by the
      # sign-in action, so it must be up before the Endpoint.
      Alternera.Accounts.SignInThrottle,

      # Proxy infrastructure supervisor (manages all proxy-related processes)
      # Uses :rest_for_one strategy internally to handle dependencies
      Alternera.Proxy.Supervisor,

      # The Workbench of each browser tab, by its websocket's transport pid
      # (`AlterneraWeb.Workbench.open/3`). Before the Endpoint, whose
      # sockets mount the Workbenches that register here.
      {Registry, keys: :unique, name: AlterneraWeb.WorkbenchRegistry},
      # Which Workbench process shows each named Workbench
      # (`AlterneraWeb.Workbench.Saved.hold/1`).
      {Registry, keys: :duplicate, name: AlterneraWeb.SavedWorkbenchHolders},

      # Web UI (depends on core + proxy infrastructure)
      AlterneraWeb.Endpoint,
      {AshAuthentication.Supervisor, [otp_app: :alternera]}
    ]

    # Reverse-proxy ingress (feature 026): included when the installation
    # flag allows it; its own init/1 consults the boot-snapshot licensing
    # check, which the Loader above has taken by then, and returns :ignore
    # when unlicensed. Isolated from Proxy.Supervisor's :rest_for_one chain
    # on purpose.
    # The resource packages' repo, once the licence is read (spec 069).
    # and the pipeline lookups' cache, which listens for drops on PubSub.
    children =
      insert_after(
        children,
        Alternera.Licensing.Loader,
        resource_repo_children() ++ [Alternera.Resources.Cache]
      )

    children = children ++ Alternera.ReverseProxy.Supervisor.child_spec_if_enabled()

    # Alternera's own watching of systems (plan 072 phase 6), off in test.
    children = children ++ Watcher.child_spec_if_enabled()

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Alternera.Supervisor]

    case Supervisor.start_link(children, opts) do
      {:ok, _pid} = result ->
        # A short TOKEN_SIGNING_SECRET is reported, not refused (yet).
        Task.start(fn -> SigningSecretCheck.run() end)

        # Clean up stale WebSocket sessions from THIS instance's previous run.
        # Scoped to our own instance_id so, in a multi-instance deployment,
        # booting here never closes another instance's live sessions. Dead
        # instances' sessions are reaped by the cluster-wide OrphanSweepWorker.
        Task.start(fn ->
          # Use 0 minutes to close any "connected"/"connecting" sessions immediately
          # `:retention_horizon`, not the default one-interval window: this
          # pass is the ONLY thing that closes sessions our own previous run
          # left open (OrphanSweepWorker covers dead and NULL instances), and
          # a long-lived WebSocket can easily have started further back than
          # one interval. Anything it skips stays "connected" forever.
          WebSocketSessionCleanup.cleanup_stale_sessions(
            stale_after_minutes: 0,
            lookback: :retention_horizon,
            instance_id: Alternera.InstanceIdentity.id()
          )
        end)

        # Promptly fail THIS instance's own runs left unfinished by the
        # restart (instance-scoped, so it never touches runs executing on
        # another instance). A :pending run whose job is still to come, as
        # after RestartWorker's own halt, is spared. Dead-instance runs are
        # handled by OrphanSweepWorker.
        Task.start(fn ->
          ObservatoryTestRun.fail_own_orphaned_runs(boot_time)
        end)

        # Resource-package records whose tenant is gone (spec 069).
        queue_resource_sweep()

        # Copies of connected exchanges taken before copies held all a
        # preview reads, taken again while the exchanges are stored
        # (`Pipelines.ExchangeCopyRefresh`). Off in test.exs: a boot-time
        # Task would write outside the ExUnit sandbox.
        if Application.get_env(:alternera, :refresh_exchange_copies_on_boot, true) do
          Task.start(fn -> ExchangeCopyRefresh.run() end)
        end

        rekey_client_keys()

        recover_environment_compiles()

        # Ensure the "local" Observatory target exists (027). Idempotent —
        # never overwrites an existing local target. Only when Observatory is
        # enabled, so plain deployments don't touch the table at every boot.
        # test.exs disables the boot seed (:observatory_seed_local_target) —
        # a boot-time Task would commit OUTSIDE the ExUnit sandbox and leak a
        # row into the test DB; tests call the seeder explicitly instead.
        if Alternera.Features.observatory_enabled?() and
             Application.get_env(:alternera, :observatory_seed_local_target, true) do
          Task.start(fn ->
            LocalTargetSeeder.seed()
          end)
        end

        # Ensure the secure forward-proxy listener has an endpoint TLS
        # identity (feature 029, amendment 4). Idempotent — no-op once an
        # active EndpointCertificate row exists. Skipped when:
        #   * :provision_endpoint_cert is explicitly false (test.exs — a
        #     boot-time Task would commit OUTSIDE the ExUnit sandbox and
        #     leak a row into the test DB, same rationale as the
        #     Observatory seed above; EndpointCertificateProvisioner tests
        #     call ensure_provisioned/1 directly instead)
        #   * the operator already provisioned SECURE_INGRESS_CERTFILE/
        #     KEYFILE — env-provisioned material always wins
        #   * :secure_ingress is not licensed at boot
        secure_ingress_cfg = Application.get_env(:alternera, :secure_ingress, [])

        if Keyword.get(secure_ingress_cfg, :provision_endpoint_cert, true) and
             SecureIngress.configured_cert_paths() == nil and
             Alternera.Licensing.feature_enabled_at_boot?(:secure_ingress) do
          Task.start(fn ->
            EndpointCertificateProvisioner.ensure_provisioned()
            # Also covers "active row exists but this node's files are gone"
            # (fresh node, wiped data dir) and "the files are a certificate
            # another node has since replaced": re-materializes from the DB
            # so the listener's per-connection file check serves the active
            # row. EndpointCertificateReconciler repeats this periodically.
            _ = EndpointCertificateProvisioner.materialized_paths()
          end)
        end

        # Attach telemetry handlers after supervisor starts
        PassthroughMetrics.attach_handlers()
        PipelinesHandler.setup()
        start_observatory_instance_queue()
        result

      error ->
        error
    end
  end

  @doc """
  Runs on SIGTERM before the supervision tree is taken down.

  Its whole job is to make the shutdown *visible to a load balancer*. OTP
  terminates children in reverse order and `AlterneraWeb.Endpoint` is
  listed after `Proxy.Supervisor`, so by the time `HttpProxyServer.terminate/2`
  sets the `:shutting_down` flag, Phoenix has already stopped serving — an LB
  polling `GET /up` through a SIGTERM never saw a 503, only refused
  connections. It still evicted the node, just abruptly, dropping whatever it
  had in flight to it.

  `prep_stop/1` runs while the tree is fully up, so marking the node draining
  here does reach `/up`. The hold that follows gives the LB time to poll and
  act before anything stops listening; `Defaults.shutdown_drain_hold_seconds/0`
  is 0 by default, so this is a no-op unless a deployment opts in.

  Never allowed to raise: a crash here aborts the orderly stop, which is a far
  worse outcome than a missed drain window.
  """
  @impl true
  def prep_stop(state) do
    ProxyHelpers.start_draining()

    case shutdown_drain_hold_seconds() do
      0 ->
        :ok

      hold ->
        Logger.info(
          "[proxy-shutdown] pre-stop hold #{hold}s — marked draining, /up answers 503 while " <>
            "the endpoint is still up (#{ConnectionTracker.count()} active connections)"
        )

        Process.sleep(hold * 1_000)

        Logger.info(
          "[proxy-shutdown] pre-stop hold elapsed — bringing the supervision tree down " <>
            "(#{ConnectionTracker.count()} active connections)"
        )
    end

    state
  rescue
    error ->
      Logger.error("[proxy-shutdown] prep_stop failed: #{inspect(error)}")
      state
  end

  # Upper bound on the pre-stop hold. The in-flight connection drain
  # (`ConnectionTracker.shutdown_all/1`) only runs once the supervision tree
  # starts coming down, i.e. AFTER this hold — so a hold longer than the
  # orchestrator's grace period means SIGKILL lands mid-sleep and no drain
  # phase ever runs, which is strictly worse than no hold at all. An LB needs
  # a few check intervals to notice a 503; nothing legitimate needs minutes.
  @max_shutdown_drain_hold_seconds 120

  # Validated read of `Defaults.shutdown_drain_hold_seconds/0`. Always returns
  # a non-negative integer ≤ the cap; anything else is logged and treated as
  # "no hold" (or the cap) rather than crashing the orderly stop.
  defp shutdown_drain_hold_seconds do
    case Defaults.shutdown_drain_hold_seconds() do
      hold when is_integer(hold) and hold > @max_shutdown_drain_hold_seconds ->
        Logger.warning(
          "[proxy-shutdown] shutdown_drain_hold_seconds=#{hold} exceeds the " <>
            "#{@max_shutdown_drain_hold_seconds}s cap — clamping. A hold longer than the " <>
            "orchestrator's grace period would be SIGKILLed before the connection drain runs."
        )

        @max_shutdown_drain_hold_seconds

      hold when is_integer(hold) and hold >= 0 ->
        hold

      other ->
        Logger.warning(
          "[proxy-shutdown] ignoring invalid shutdown_drain_hold_seconds=#{inspect(other)} " <>
            "(expected a non-negative integer) — no pre-stop hold"
        )

        0
    end
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    AlterneraWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  # Starts this instance's private Observatory run-execution queue — see
  # `Observatory.instance_queue/0` for the pinning and
  # `Observatory.instance_queue_limit/0` for why its concurrency is NOT 1. `local_only: true` because the default
  # start_queue propagates to every Oban instance on the shared database,
  # which is exactly what pinning must avoid. Skipped under Oban's testing
  # modes, which run no queues at all.
  defp start_observatory_instance_queue do
    if Oban.config().testing == :disabled do
      case Oban.start_queue(
             queue: Alternera.Observatory.instance_queue(),
             limit: Alternera.Observatory.instance_queue_limit(),
             local_only: true
           ) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.error(
            "Failed to start the Observatory instance queue — run pinning is broken " <>
              "on this instance until restart: #{inspect(reason)}"
          )
      end
    end
  end

  # Setup file logging with Erlang's built-in :logger_std_h handlers
  # These support automatic log rotation based on file size
  defp setup_file_logging do
    config = Application.get_env(:alternera, :log_rotation, [])

    if Keyword.get(config, :enabled, true) do
      log_dir = Keyword.get(config, :log_dir, "logs")
      File.mkdir_p!(log_dir)

      # Debug log handler (captures all levels) - can be disabled via config
      debug_config = Keyword.get(config, :debug, [])

      if Keyword.get(debug_config, :enabled, true) do
        add_rotating_file_handler(
          :debug_file,
          Path.join(log_dir, Keyword.get(debug_config, :filename, "debug.log")),
          :debug,
          debug_config
        )
      end

      # Info log handler (info level and above)
      info_config = Keyword.get(config, :info, [])

      add_rotating_file_handler(
        :info_file,
        Path.join(log_dir, Keyword.get(info_config, :filename, "alternera.log")),
        :info,
        info_config
      )

      # Error log handler (error level and above)
      error_config = Keyword.get(config, :error, [])

      add_rotating_file_handler(
        :error_file,
        Path.join(log_dir, Keyword.get(error_config, :filename, "error.log")),
        :error,
        error_config
      )

      Logger.info("File logging with rotation enabled in #{log_dir}")
    else
      Logger.info("File logging disabled")
    end
  end

  defp add_rotating_file_handler(handler_id, file_path, level, config) do
    # Remove handler if it already exists (for hot code reload)
    :logger.remove_handler(handler_id)

    # Build the handler config with rotation settings
    handler_config = %{
      config: %{
        file: String.to_charlist(file_path),
        # Default to 50MB if not specified
        max_no_bytes: Keyword.get(config, :max_no_bytes, 50 * 1024 * 1024),
        # Default to 5 rotated files
        max_no_files: Keyword.get(config, :max_no_files, 5),
        # Compress rotated files by default
        compress_on_rotate: Keyword.get(config, :compress_on_rotate, true)
      },
      level: level,
      # Template built from the console's metadata list so request_id /
      # con_id / ten_id / exch_id land in the files as well as on stdout.
      formatter: {FileLogFormat, FileLogFormat.formatter_config()}
    }

    case :logger.add_handler(handler_id, :logger_std_h, handler_config) do
      :ok ->
        Logger.debug("Added rotating file handler #{handler_id} -> #{file_path}")

      {:error, {:already_exist, _}} ->
        # Handler already exists, which is fine
        :ok

      {:error, reason} ->
        Logger.warning("Failed to add file handler #{handler_id}: #{inspect(reason)}")
    end
  end

  # SSL debugging can be enabled via environment variable if needed.
  # The resource packages' repo (spec 069, research R3) runs only when there is
  # something to serve: a configured package and a licence that includes
  # resources. The licence is known once `Licensing.Loader` has read it from
  # the database, so the child sits after the loader and decides when it
  # starts, answering `:ignore` without the licence; a licence that gains
  # resources later starts the repo at the next boot. Where its default
  # dynamic repo is another repo (the main Repo, in the tests), its queries
  # run there and it has no pool to start.
  defp resource_repo_children do
    alias Alternera.Resource.Repo, as: ResourceRepo

    if Alternera.Resources.Registry.all() != [] and
         ResourceRepo.get_dynamic_repo() == ResourceRepo do
      [
        %{
          id: ResourceRepo,
          start: {__MODULE__, :start_resource_repo, []},
          type: :supervisor
        }
      ]
    else
      []
    end
  end

  @doc false
  def start_resource_repo do
    if Alternera.Licensing.feature_enabled_at_boot?(:resources),
      do: Alternera.Resource.Repo.start_link(),
      else: :ignore
  end

  # Client keys' hashes from before the server key was used, or under a
  # replaced one. Off in test.exs: a boot-time Task would write outside the
  # ExUnit sandbox.
  defp rekey_client_keys do
    if Application.get_env(:alternera, :rekey_client_keys_on_boot, true),
      do: Task.start(fn -> ClientKeyRekey.run() end)
  end

  # The cron runs the sweep daily; once at boot catches a cleanup that failed
  # while this node was down. Only with a running resource repo, which the
  # licence decides at boot. Off in test.exs: it would write outside the
  # sandbox.
  # Environment sets whose compile was left undone: by a stop during it, a
  # licence added since, or an upgrade that changed what a compiled module
  # must match (`Pipelines.EnvironmentCompiles`). Off in test.exs with the
  # compiles themselves: a boot-time Task would write outside the sandbox.
  defp recover_environment_compiles do
    if EnvironmentCompiles.background?() do
      Task.start(fn -> EnvironmentCompiles.recover_all() end)
    end
  end

  defp queue_resource_sweep do
    alias Alternera.Resources.TenantCleanup
    alias Alternera.Resources.TenantSweeper

    if Application.get_env(:alternera, :sweep_resource_tenants_on_boot, true) and
         Alternera.Resources.Registry.all() != [] and
         TenantCleanup.repo_running?() do
      Task.start(fn ->
        case Oban.insert(TenantSweeper.new(%{})) do
          {:ok, _job} ->
            :ok

          {:error, reason} ->
            Logger.error("Could not queue the boot-time resource sweep: #{inspect(reason)}")
        end
      end)
    end
  end

  defp insert_after(children, anchor, extra) do
    {before, rest} = Enum.split(children, Enum.find_index(children, &(&1 == anchor)) + 1)
    before ++ extra ++ rest
  end

  defp maybe_enable_ssl_debug do
    if System.get_env("ENABLE_SSL_DEBUG") == "true" do
      :application.set_env(:ssl, :debug, true)
      :application.set_env(:ssl, :log_level, :debug)
      IO.puts("SSL low-level debugging enabled")
    end
  end
end
