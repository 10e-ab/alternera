defmodule Alternera.Proxy.Supervisor do
  @moduledoc """
  Supervisor for proxy-related processes.

  Uses :rest_for_one strategy to ensure that if a critical dependency fails,
  all dependent processes (including the proxy server) are restarted in order.
  This prevents race conditions where the proxy server accepts connections
  before its dependencies (like SettingsCache) are ready. The children list
  in `init/1` is the authoritative startup order; per-child comments state
  the ordering constraints.

  Direct children are ONLY processes the data plane depends on. Everything
  that merely records, measures, or cleans up lives one level down in
  `RecordingAndCleanupSupervisor` (a one_for_one island), so its crashes
  restart one child instead of the listener — see that module's moduledoc
  for the full isolation and degradation contract.

  ⚠️ Ordering constraint: RecordingBufferTables must start BEFORE the island.
  It owns the recording-buffer/counter ETS tables the island's children write
  to. This is enforced structurally: RecordingBufferTables raises at init if
  a table already exists with a foreign owner, and each island child asserts
  its tables exist (`RecordingBufferTables.ensure_tables!/1`) instead of
  creating them. A broken ordering therefore fails the boot loudly rather
  than silently handing table ownership to a crash-prone child. Do not hoist
  the island (or its children) above RecordingBufferTables or out of this tree.
  """
  use Supervisor

  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.Interceptors.SimulationHook
  alias Alternera.Proxy.Interceptors.TestHook
  alias Alternera.Proxy.Streaming.H1Dialer

  def start_link(init_arg) do
    Supervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl true
  def init(_init_arg) do
    # Long-lived dial executors for the pools' async worker init.
    # Ephemeral socket owners (dial-in-task) triggered VM segfaults
    # under Overload churn — see H1Dialer's moduledoc. Started before
    # the listener so the first lazily-spawned pool can dial.
    children =
      [
        # Owns the recording-buffer ETS tables so queued rows survive a
        # buffer crash — MUST start before the buffer children below.
        Alternera.Proxy.RecordingBufferTables
      ] ++
        [
          # One-for-one island for recording, observability, and cleanup
          # children. Placed before the listener (boot ordering) and after
          # RecordingBufferTables (table ownership — see moduledoc warning).
          # Crashes inside it CANNOT restart the proxy server.
          Alternera.Proxy.RecordingAndCleanupSupervisor,
          # Pool manager for graceful pool recreation when settings change
          Alternera.Proxy.PoolManager
          # What the data plane needs of pipelines and tests at this place
          # in the order (`Proxy.Interceptors`): the engine and the compiled
          # runtimes.
        ] ++
        PipelineHook.runtime_children() ++
        TestHook.runtime_children() ++
        [
          # Rate limit manager for tracking counters and mode state
          Alternera.RateLimiting.RateLimitManager,
          # Registry for broadcasting stream budget SETTINGS updates to Http2Handlers
          {Registry, keys: :duplicate, name: Alternera.Http2HandlerRegistry},
          # Adaptive H2 inbound window based on system RAM pressure.
          # Placed before StreamBudget so the persistent_term key is populated before
          # any H2 connection expansion logic runs.
          Alternera.Proxy.MemoryPressure,
          # Per-tenant HTTP/2 stream budget (AIMD adaptive limiting).
          # Placed before SettingsCache so that under :rest_for_one, a StreamBudget
          # crash restarts SettingsCache and the proxy server (ensuring clean state),
          # but does not restart earlier children (RecordingAndCleanupSupervisor,
          # RateLimitManager, etc.).
          # StreamBudget is designed to be recoverable:
          # ETS tables are recreated in init, and in-flight streams gracefully degrade.
          Alternera.Proxy.StreamBudget,
          # The bytes held in memory for pipelines' body steps, instance-wide
          # (`body_max_bytes` lets a pipeline raise the tenant cap). Its
          # tables are recreated empty on a restart, like StreamBudget's.
          Alternera.Proxy.HeldBytesBudget,
          # The bytes of held bodies' spool files on disk, instance-wide;
          # its claims are recreated empty on a restart too.
          Alternera.Proxy.HeldDiskBudget,
          # Settings cache MUST come before proxy server (server depends on it)
          Alternera.SettingsCache,
          # Connection admission controller for overload protection
          # Limits concurrent handshakes to prevent CPU exhaustion under load
          Alternera.Proxy.ConnectionAdmission,
          # Auth rate limiter for blocking IPs with too many failed auth attempts
          Alternera.Proxy.AuthRateLimiter,
          # Usage plans' rate limits and quotas, read on every request at a
          # site or by a client with a plan
          Alternera.Proxy.ClientLimits.Supervisor,
          # Single-use loopback auth tokens for the replay/probe executors.
          # Must start before HttpProxyServer so the Authenticator can consume
          # tokens on the first request.
          Alternera.Proxy.InternalAuth
          # The auth token cache, then the pipeline store's writers, flights
          # and sweeper (`Proxy.Interceptors`).
        ] ++
        TestHook.service_children() ++
        SimulationHook.children() ++
        PipelineHook.service_children() ++
        [
          # Reaps per-connection handler processes for ConnectionTracker cleanup.
          # Must start before AcceptWorkerSupervisor so workers can hand off
          # handler monitoring to it instead of blocking their own accept loops.
          Alternera.Proxy.ConnectionReaper,
          # Accept worker supervisor - manages the pool of accept workers
          # Must start before HttpProxyServer so it's ready to receive workers
          Alternera.Proxy.AcceptWorkerSupervisor,
          # Streaming-path upstream connection registries/supervisors (FR-017a/b).
          # Must come before HttpProxyServer so codecs can acquire holders.
          # H2AlpnCache: short-TTL "upstream refused h2" negative cache — lets
          # acquire skip the per-request TLS handshake to H1-only upstreams.
          Alternera.Proxy.Streaming.H2AlpnCache,
          Alternera.Proxy.Streaming.H2HolderRegistry,
          Alternera.Proxy.Streaming.H2HolderSupervisor,
          # Per-key acquire serializer registry + supervisor — closes
          # the race that previously let concurrent `acquire/5` calls
          # spawn duplicate upstream holders for the same key.
          Alternera.Proxy.Streaming.H2AcquireRegistry,
          Alternera.Proxy.Streaming.H2AcquireSupervisor,
          # H1 streaming-path connection pools (FR-017a). One NimblePool
          # pool per (tenant_id, host, port, scheme), spawned lazily by
          # H1ConnectionPool.acquire/5 and named via H1PoolRegistry.
          Alternera.Proxy.Streaming.H1PoolRegistry,
          Alternera.Proxy.Streaming.H1PoolSupervisor,
          # Idle-pool sweeper. Owns the activity-tracking ETS table that
          # H1ConnectionPool.transaction/3 writes to on every checkout.
          Alternera.Proxy.Streaming.H1PoolSweeper
        ] ++
        H1Dialer.pool_specs() ++ proxy_server_child()

    # Use :rest_for_one strategy:
    # If SettingsCache (or any earlier child) crashes and restarts,
    # HttpProxyServer will also restart to ensure it doesn't operate
    # with stale cached data or missing dependencies.
    #
    # Intensity is chosen explicitly (default would be 3 in 5s). Each
    # cascade through the listener costs ~10s of graceful drain, so slow
    # cascades can never trip any small-window limit — this ceiling only
    # matters for fast-failing restarts (a child crashing in init, e.g.
    # SettingsCache's initial DB load during an outage). 10 in 10s rides
    # out a brief DB blip instead of giving up after ~3 quick failures,
    # while still escalating to the application supervisor (and app exit,
    # which ops will notice) if the tree genuinely cannot come up.
    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 10, max_seconds: 10)
  end

  defp proxy_server_child do
    # Start proxy server unless explicitly disabled
    # In test environment, set DISABLE_PROXY_SERVER=true
    # A load node listens at no door (`Alternera.NodeRole`).
    if System.get_env("DISABLE_PROXY_SERVER") != "true" and not Alternera.NodeRole.load?() do
      # Precedence: :proxy (env var overrides) -> :proxy_defaults (config.exs)
      proxy_config = Application.get_env(:alternera, :proxy, [])
      proxy_defaults = Application.get_env(:alternera, :proxy_defaults, [])

      proxy_port =
        Keyword.get(proxy_config, :port, Keyword.get(proxy_defaults, :port, 8888))

      accept_workers =
        Keyword.get(
          proxy_config,
          :accept_workers,
          Keyword.get(proxy_defaults, :accept_workers, 10)
        )

      [{Alternera.Proxy.HttpProxyServer, [port: proxy_port, accept_workers: accept_workers]}]
    else
      []
    end
  end
end
