defmodule AlterneraProxy.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  # The composition root: it starts the core and the web endpoint, so it is
  # the one module allowed to reference both (see `AlterneraProxy`'s boundary).
  use Boundary,
    top_level?: true,
    deps: [
      AlterneraProxy,
      AlterneraProxyWeb,
      AlterneraProxy.{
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

  alias AlterneraProxy.Accounts.SigningSecretCheck
  alias AlterneraProxy.Assistant.Availability
  alias AlterneraProxy.Logging.FileLogFormat
  alias AlterneraProxy.Mcp.SessionStore
  alias AlterneraProxy.Observatory.LiveOutput
  alias AlterneraProxy.Observatory.LocalTargetSeeder
  alias AlterneraProxy.Observatory.TestRun, as: ObservatoryTestRun
  alias AlterneraProxy.Pipelines.ExchangeCopyRefresh
  alias AlterneraProxy.Pipelines.Guards
  alias AlterneraProxy.Pipelines.OutsideWork
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.Store.Flight, as: StoreFlight
  alias AlterneraProxy.Pipelines.Store.Limits, as: StoreLimits
  alias AlterneraProxy.Pipelines.Store.Table, as: StoreTable
  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.Proxy.ConnectionCleanupWorker
  alias AlterneraProxy.Proxy.ConnectionTracker
  alias AlterneraProxy.Proxy.Interceptors
  alias AlterneraProxy.Proxy.ProxyHelpers
  alias AlterneraProxy.Proxy.RecordingOutage
  alias AlterneraProxy.Proxy.RecordingTasks
  alias AlterneraProxy.Proxy.SecureIngress
  alias AlterneraProxy.Proxy.SiteCache
  alias AlterneraProxy.Proxy.Streaming.H1Connection
  alias AlterneraProxy.Proxy.WebSocketSessionCleanup
  alias AlterneraProxy.ReservedUpstreams
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.SSL.CertificateManager
  alias AlterneraProxy.SSL.CertificateVerifier
  alias AlterneraProxy.SSL.EndpointCertificateProvisioner
  alias AlterneraProxy.StreamBuffer.ClusterRelay
  alias AlterneraProxy.Telemetry.MetricsAccumulator
  alias AlterneraProxy.Telemetry.PassthroughMetrics
  alias AlterneraProxy.Telemetry.PipelinesHandler
  alias AlterneraProxy.Testing.AuthHostMatcher
  alias AlterneraProxy.Testing.TestMatcher
  alias AlterneraProxy.Testing.TestsStorage
  alias AlterneraProxy.Testing.VariableSubstitutor
  alias AlterneraProxy.TrustedProxies
  alias AlterneraProxyWeb.Search.ResultCache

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
    TrustedProxies.configure!(Application.get_env(:alternera_proxy, :web_trusted_proxies))

    # A misconfigured plugin stops the boot instead of surfacing as an
    # uninstalled step in the first pipeline that names it.
    PluginRegistry.check_configured!()
    PluginRegistry.check_build!()

    # The same for resource packages (spec 069): a domain that is not a
    # package, a package id or resource name taken twice, a contract major
    # this proxy does not implement, or a list that differs from the build's.
    AlterneraProxy.Resources.Registry.check_configured!()
    AlterneraProxy.Resources.Registry.check_build!()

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
    AlterneraProxy.InstanceIdentity.init()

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
    AlterneraProxy.HostPattern.init_report_counter()

    # Initialize pipelines cache (ETS table)
    AlterneraProxy.Pipelines.start_cache()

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
    AlterneraProxy.StreamBuffer.init_watch_table()

    # Per-request metrics table that every emitting process writes to and
    # PerformanceMetrics drains — owned here so it outlives that process.
    MetricsAccumulator.init()

    # In-flight counter for the unlinked processes recording writes run on, so
    # RecordingDrainBarrier can wait for them at shutdown. Owned here for the
    # same reason as the two above: it outlives the recording island.
    RecordingTasks.init()

    # Initialize shared TTL record cache (replaces per-LiveView pdict caches)
    AlterneraProxy.RecordCache.init()

    # Pipeline store tables (spec 062) and the store-config cache, owned
    # here so the entries outlive a restart of the writers that fill them.
    StoreTable.init()
    StoreLimits.init()
    StoreFlight.init_table()
    ResultCache.init_cache()

    # Settings ETS table owned here so cached settings survive SettingsCache
    # restarts (stale-but-usable during a DB outage instead of empty)
    AlterneraProxy.SettingsCache.init_cache()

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
      AlterneraProxyWeb.Telemetry,
      AlterneraProxy.Repo,
      # TrafficRepo for high-throughput traffic inserts (synchronous_commit=off)
      AlterneraProxy.TrafficRepo,
      # ObanRepo for background jobs (keeps Oban queries out of app metrics)
      AlterneraProxy.ObanRepo,
      # SearchRepo for search queries (separate pool, higher statement_timeout)
      AlterneraProxy.SearchRepo,
      # Cloak vault for encrypting sensitive data (variables/secrets)
      AlterneraProxy.Vault,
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
      AlterneraProxy.Email.OAuthToken,
      # Which node watches which live stream; ClusterRelay joins it.
      ClusterRelay.pg_child_spec(),
      {Phoenix.PubSub, name: AlterneraProxy.PubSub},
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
      AlterneraProxy.Licensing.Loader,
      # The SSRF allowlist saved on Admin → Allowed addresses, snapshotted for the dial
      # path. After the licence loader, which has waited for the database,
      # and ahead of the proxy listeners, so the first dial sees it.
      AlterneraProxy.SsrfAllowlist.Loader,
      # The roots upstream TLS dials trust and the certificates they refuse
      # (managed Mozilla list, blocklists). Ahead of the listeners, so the
      # first dial sees the operator's choices.
      AlterneraProxy.SSL.TrustStore.Loader,
      {Oban, Application.fetch_env!(:alternera_proxy, Oban)},
      {DNSCluster, query: Application.get_env(:alternera_proxy, :dns_cluster_query) || :ignore},
      # Registry to track LiveView pause states
      {Registry, keys: :duplicate, name: AlterneraProxy.LiveViewRegistry},
      # Editing sessions (feature 055): one process per open pipeline,
      # holding its shared working copy. Web-side and here, not under the
      # proxy or recording supervisors, so an editing crash never restarts
      # a proxy child and the reverse. After PubSub (a session subscribes
      # to its tenant's pipeline writes) and the Repo (its draft row).
      {Registry, keys: :unique, name: AlterneraProxy.Editing.SessionRegistry},
      # Review sessions (spec 060): one per tenant reviewing its failing
      # and stale tests, started under the editing sessions' supervisor.
      {Registry, keys: :unique, name: AlterneraProxy.Review.SessionRegistry},
      AlterneraProxy.Editing.SessionSupervisor,
      AlterneraProxy.Editing.EndedDrafts,
      # Assistant conversations (spec 057): one process per active
      # conversation, owning its coding agent's turn.
      {Registry, keys: :unique, name: AlterneraProxy.Assistant.ConversationRegistry},
      AlterneraProxy.Assistant.ConversationSupervisor,
      # Task supervisor for background jobs (LiveView search/timeline queries,
      # async rule-compilation jobs from Pipelines.CompilationSupervisor)
      {Task.Supervisor, name: AlterneraProxy.TaskSupervisor},
      # The tasks a codec runs pipeline phases in
      # (`Proxy.Streaming.PhaseTask`): one or more per exchange, so they get
      # supervisors of their own, one per scheduler, picked by the calling
      # process. Under the one supervisor above every start, and every
      # task's exit signal, went through one process's signal queue, and
      # under load the schedulers spun on its lock.
      {PartitionSupervisor,
       child_spec: Task.Supervisor, name: AlterneraProxy.Proxy.Streaming.PhaseTask.Supervisors},
      # ProxyMonitor telemetry metrics
      AlterneraProxy.Telemetry.ProxyMonitorMetrics,
      # Instance liveness beacon (multi-instance orphan-sweep coordination).
      # Deliberately supervised here, NOT in the recording island: if that
      # island escalates and dies, this node must keep heartbeating or a peer
      # would declare it dead and close its live connection rows.
      AlterneraProxy.Monitoring.InstanceHeartbeat,
      # Upstream client-identity ETS cache (feature 028). Owns the table the
      # outbound dial path reads on every TLS connect; must be up before
      # Proxy.Supervisor starts accepting traffic.
      AlterneraProxy.SSL.ClientIdentityStore,
      # Inbound client-certificate registration cache (feature 029). Owns the
      # fingerprint table the secure-ingress accept path reads after every
      # client-cert TLS handshake; must be up before Proxy.Supervisor.
      AlterneraProxy.SSL.ProxyClientCertStore,
      # Trusted issuers' public keys, read by the reverse door's JWT sign-in
      # (`Proxy.JwtSignIn`); must be up before Proxy.Supervisor.
      AlterneraProxy.Proxy.JwksCache,
      # Introspection issuers' answers about bearer tokens, read by the same
      # sign-in; must be up before Proxy.Supervisor.
      AlterneraProxy.Proxy.IntrospectionCache,
      # Rewrites this node's generated endpoint certificate files when the
      # active row changes on another node. Ignored (not started) unless
      # this installation provisions its own endpoint certificate.
      {AlterneraProxy.SSL.EndpointCertificateReconciler,
       operator_certificate?: SecureIngress.configured_cert_paths() != nil},
      # Compressed mock bodies, keyed by test version and coding, so a mock
      # with a remembered content-encoding is compressed once, not per serve.
      AlterneraProxy.Testing.MockCompressionCache,
      AlterneraProxy.Testing.MockConcurrency,
      # Prepared Lua states of Script pipeline steps, one per script source.
      # Owns the public table the sandboxed call processes read and fill.
      AlterneraProxy.Plugins.Script.Cache,
      # The Script calls in flight, in a table that outlives the Reaper.
      AlterneraProxy.Plugins.Script.ReaperTable,
      # Kills a Script call process whose request went away first, or that
      # outlived its deadline.
      AlterneraProxy.Plugins.Script.Reaper,
      # Kills the process running a pipeline step that ran past its time
      # left (`docs/STEP_TIMEOUT_ENFORCEMENT.md`).
      AlterneraProxy.Pipelines.StepWatchdog,

      # Failed web sign-in counters (per address, per account); read by the
      # sign-in action, so it must be up before the Endpoint.
      AlterneraProxy.Accounts.SignInThrottle,

      # Proxy infrastructure supervisor (manages all proxy-related processes)
      # Uses :rest_for_one strategy internally to handle dependencies
      AlterneraProxy.Proxy.Supervisor,

      # The Workbench of each browser tab, by its websocket's transport pid
      # (`AlterneraProxyWeb.Workbench.open/3`). Before the Endpoint, whose
      # sockets mount the Workbenches that register here.
      {Registry, keys: :unique, name: AlterneraProxyWeb.WorkbenchRegistry},
      # Which Workbench process shows each named Workbench
      # (`AlterneraProxyWeb.Workbench.Saved.hold/1`).
      {Registry, keys: :duplicate, name: AlterneraProxyWeb.SavedWorkbenchHolders},

      # Web UI (depends on core + proxy infrastructure)
      AlterneraProxyWeb.Endpoint,
      {AshAuthentication.Supervisor, [otp_app: :alternera_proxy]}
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
        AlterneraProxy.Licensing.Loader,
        resource_repo_children() ++ [AlterneraProxy.Resources.Cache]
      )

    children = children ++ AlterneraProxy.ReverseProxy.Supervisor.child_spec_if_enabled()

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: AlterneraProxy.Supervisor]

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
            instance_id: AlterneraProxy.InstanceIdentity.id()
          )
        end)

        # Promptly fail THIS instance's own runs left :running by the restart
        # (instance-scoped, so it never touches runs executing on another
        # instance). :pending runs and dead-instance runs are handled by the
        # StuckRunCleanupWorker (5min timeout) and OrphanSweepWorker respectively.
        Task.start(fn ->
          ObservatoryTestRun.fail_own_orphaned_runs(boot_time)
        end)

        # Resource-package records whose tenant is gone (spec 069).
        queue_resource_sweep()

        # Copies of connected exchanges taken before copies held all a
        # preview reads, taken again while the exchanges are stored
        # (`Pipelines.ExchangeCopyRefresh`). Off in test.exs: a boot-time
        # Task would write outside the ExUnit sandbox.
        if Application.get_env(:alternera_proxy, :refresh_exchange_copies_on_boot, true) do
          Task.start(fn -> ExchangeCopyRefresh.run() end)
        end

        # Ensure the "local" Observatory target exists (027). Idempotent —
        # never overwrites an existing local target. Only when Observatory is
        # enabled, so plain deployments don't touch the table at every boot.
        # test.exs disables the boot seed (:observatory_seed_local_target) —
        # a boot-time Task would commit OUTSIDE the ExUnit sandbox and leak a
        # row into the test DB; tests call the seeder explicitly instead.
        if AlterneraProxy.Features.observatory_enabled?() and
             Application.get_env(:alternera_proxy, :observatory_seed_local_target, true) do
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
        secure_ingress_cfg = Application.get_env(:alternera_proxy, :secure_ingress, [])

        if Keyword.get(secure_ingress_cfg, :provision_endpoint_cert, true) and
             SecureIngress.configured_cert_paths() == nil and
             AlterneraProxy.Licensing.feature_enabled_at_boot?(:secure_ingress) do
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
  terminates children in reverse order and `AlterneraProxyWeb.Endpoint` is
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
    AlterneraProxyWeb.Endpoint.config_change(changed, removed)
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
             queue: AlterneraProxy.Observatory.instance_queue(),
             limit: AlterneraProxy.Observatory.instance_queue_limit(),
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
    config = Application.get_env(:alternera_proxy, :log_rotation, [])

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
        Path.join(log_dir, Keyword.get(info_config, :filename, "alternera_proxy.log")),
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
    alias AlterneraProxy.Resource.Repo, as: ResourceRepo

    if AlterneraProxy.Resources.Registry.all() != [] and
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
    if AlterneraProxy.Licensing.feature_enabled_at_boot?(:resources),
      do: AlterneraProxy.Resource.Repo.start_link(),
      else: :ignore
  end

  # The cron runs the sweep daily; once at boot catches a cleanup that failed
  # while this node was down. Only with a running resource repo, which the
  # licence decides at boot. Off in test.exs: it would write outside the
  # sandbox.
  defp queue_resource_sweep do
    alias AlterneraProxy.Resources.TenantCleanup
    alias AlterneraProxy.Resources.TenantSweeper

    if Application.get_env(:alternera_proxy, :sweep_resource_tenants_on_boot, true) and
         AlterneraProxy.Resources.Registry.all() != [] and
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
