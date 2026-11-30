defmodule AlterneraProxy.Telemetry.PerformanceMetrics do
  @moduledoc """
  Performance telemetry aggregator for the Live Monitor's Metrics tab.

  Hot paths emit `:telemetry` events fire-and-forget. The per-request events
  (a request, a pool checkout, a DB query, a WebSocket message) are counted by
  the emitting process itself in `MetricsAccumulator`'s ETS table; the rare
  ones (a connection opening, a refusal) are `send`t to this singleton
  GenServer. It folds the accumulator into its in-memory windows whenever it
  reads or flushes them, and writes a per-minute snapshot to the database.
  Nothing on a proxy hot path ever blocks on this process (FR-012), and
  nothing per-request queues on it either — see `MetricsAccumulator` for what
  that cost when it did. Counters are exact. The per-request durations are
  histograms: their averages are exact and a percentile is accurate to its
  bucket, about 19%. The rare durations, which come in by message (TLS
  handshakes, WebSocket upgrades), are kept as samples.

  ## What is measured (feature 033)

  The event list is the contract in
  `specs/033-metrics-rework/contracts/telemetry_events.md` and is exposed as
  `subscribed_events/0` so a test can hold it to that contract. Before the
  rework this module subscribed to ~95 events of which only ~6 still had a
  live emitter — the old Mint pools, the old `Http2Handler` and the legacy
  WebSocket handler were deleted by features 023/024 but their subscriptions,
  and the ~70 permanently-zero snapshot columns behind them, stayed. Every
  event here has a live emitter, verified by an emission test.

  ## Two accumulators, two tables

  State is `%{tenants: %{tenant_id => window}, system: window, pipelines:
  %{{tenant_id, pipeline_id} => window}}`.

    * **Tenant-attributable** signals (requests, latency, pool checkout, H2
      streams, WebSocket sessions, reverse-site refusals whose site resolved)
      accumulate per tenant and flush to `performance_metric_snapshots`, one
      row per tenant that had samples.
    * **Installation-global** signals (secure-ingress handshakes, connection
      admission, DB queue time, recording-buffer depth) have no tenant, and
      accumulate in one system window that flushes to
      `system_metric_snapshots` — one row EVERY flush, even when idle, so the
      global timeline series has no holes while the node runs. They used to be
      copied verbatim into every tenant's row, which over-reported them by the
      tenant count in any cross-tenant aggregate.

  `snapshot_at` is the **start** of the interval, not the flush instant.

  ## Percentiles

  Per-minute rows store nearest-rank p50/p95/p99 computed from the retained
  sample lists. A range query cannot recompute a true percentile from
  per-minute percentiles, so `get_metrics_for_tenant/2` returns BOTH: the
  sample-weighted average as the headline (`latency_p95`) and the worst minute
  under a distinct key (`latency_p95_worst`). The old code silently reported
  max-of-p95 as "P95".

  ## Usage

      # Print summary report (includes queue pressure analysis)
      AlterneraProxy.Telemetry.PerformanceMetrics.report()

      # Get raw pool stats (useful during load)
      AlterneraProxy.Telemetry.PerformanceMetrics.pool_stats()

      # Queue pressure over the sampling window
      AlterneraProxy.Telemetry.PerformanceMetrics.queue_pressure_summary()
  """

  use GenServer
  require Ash.Query
  require Logger

  alias AlterneraProxy.Proxy.AcceptWorkerSupervisor
  alias AlterneraProxy.Proxy.ConnectionTracker
  alias AlterneraProxy.Proxy.FlowControl.Config, as: FlowControlConfig
  alias AlterneraProxy.Proxy.HeldBytesBudget
  alias AlterneraProxy.Proxy.Interceptors.PipelineHook
  alias AlterneraProxy.Proxy.MemoryPressure
  alias AlterneraProxy.Proxy.StreamBudget
  alias AlterneraProxy.Proxy.Streaming.PoolStats
  alias AlterneraProxy.Settings.Defaults, as: SettingsDefaults
  alias AlterneraProxy.StreamBuffer
  alias AlterneraProxy.Telemetry.InstanceHealth
  alias AlterneraProxy.Telemetry.MetricsAccumulator
  alias AlterneraProxy.Telemetry.PerformanceMetricSnapshot
  alias AlterneraProxy.Telemetry.PipelineMetricSnapshot
  alias AlterneraProxy.Telemetry.SystemMetricSnapshot

  @name __MODULE__

  # ------------------------------------------------------------------
  # Subscribed events — contracts/telemetry_events.md groups A + B + C.
  # `subscribed_events/0` is public and covered by
  # test/alternera_proxy/telemetry/subscribed_events_test.exs, which fails if
  # this list and the contract drift apart in either direction.
  # ------------------------------------------------------------------

  # Group A — kept from before the rework.
  @group_a_events [
    [:alternera_proxy, :hot_path, :total_request],
    [:alternera_proxy, :pool, :checkout],
    [:alternera_proxy, :ssl, :client_handshake],
    [:alternera_proxy, :hot_path, :authentication],
    [:alternera_proxy, :hot_path, :test_matching],
    [:alternera_proxy, :pipelines, :apply, :stop],
    [:alternera_proxy, :repo, :query],
    [:alternera_proxy, :traffic_repo, :query],
    [:alternera_proxy, :connection_admission, :rejected],
    [:alternera_proxy, :accept_worker, :rejected],
    [:alternera_proxy, :recording_buffer, :depth],
    [:alternera_proxy, :exchange_buffer, :error],
    [:alternera_proxy, :websocket_message_buffer, :error],
    [:alternera_proxy, :websocket_session_buffer, :error],
    [:alternera_proxy, :pipeline_execution_buffer, :error]
  ]

  # Group B — already emitted by the streaming/secure-ingress paths, newly
  # consumed here. No emitter changes were needed for any of these.
  @group_b_events [
    [:alternera_proxy, :streaming, :h1_pool, :checkout_full],
    [:alternera_proxy, :streaming, :h1_pool, :drain_failed],
    [:alternera_proxy, :streaming, :h2_holder, :acquire],
    [:alternera_proxy, :streaming, :h2_holder, :init],
    [:alternera_proxy, :streaming, :h2_holder, :init_failed],
    [:alternera_proxy, :streaming, :h2_holder, :terminate],
    [:alternera_proxy, :streaming, :h2_holder, :stream, :open],
    [:alternera_proxy, :streaming, :h2, :push_promise, :refused],
    [:alternera_proxy, :streaming, :bridge, :decided],
    [:alternera_proxy, :streaming, :bridge, :refused],
    [:alternera_proxy, :streaming, :send_queue, :overflow],
    [:alternera_proxy, :secure_ingress, :handshake],
    [:alternera_proxy, :secure_ingress, :refused],
    [:alternera_proxy, :secure_ingress, :preamble],
    [:alternera_proxy, :secure_ingress, :client_cert_refused],
    [:alternera_proxy, :secure_ingress, :plaintext_refused]
  ]

  # Group C — emit sites feature 033 added (WebSocket relay, reverse proxy).
  @group_c_events [
    [:alternera_proxy, :streaming, :websocket, :upgrade, :stop],
    [:alternera_proxy, :streaming, :websocket, :upgrade, :failed],
    [:alternera_proxy, :streaming, :websocket, :session, :start],
    [:alternera_proxy, :streaming, :websocket, :session, :stop],
    [:alternera_proxy, :streaming, :websocket, :message],
    [:alternera_proxy, :reverse_proxy, :accept],
    [:alternera_proxy, :reverse_proxy, :handshake],
    [:alternera_proxy, :reverse_proxy, :handshake_refused],
    [:alternera_proxy, :reverse_proxy, :refused],
    [:alternera_proxy, :connection_admission, :tenant_quota_exceeded],
    [:alternera_proxy, :ssl, :upstream_handshake]
  ]

  # Pipeline cost — per served exchange a pipeline
  # applied to (`Streaming.Recording`), per execution row written
  # (`Pipelines.Engine.execution_written/1`), and per step of a served
  # exchange the watchdog killed (`Pipelines.ProxyHook`), and per Async
  # step that started a run or found no slot (`Pipelines.Runner`).
  @pipeline_cost_events [
    [:alternera_proxy, :pipelines, :exchange],
    [:alternera_proxy, :pipelines, :execution, :written],
    [:alternera_proxy, :pipelines, :step, :killed],
    [:alternera_proxy, :pipelines, :async]
  ]

  @subscribed_events @group_a_events ++
                       @group_b_events ++ @group_c_events ++ @pipeline_cost_events

  # Queue sampling configuration
  # Sample interval: how often to capture queue depths
  @queue_sample_interval_ms 500
  # Window size: keep 60 seconds of samples (120 samples at 500ms interval)
  @queue_window_size 120
  # Flush metrics to database every 60 seconds
  @flush_interval_ms 60_000
  # Broadcast pool stats every 5 seconds
  @pool_stats_broadcast_interval_ms 5_000
  # Requests a window needs before its reductions per request means anything
  # (`reductions_min_requests/0`)
  @reductions_min_requests 100

  # Recording buffers whose depth gauge folds into the system snapshot.
  # The telemetry label maps to the snapshot column prefix.
  @buffer_prefixes %{
    exchange_buffer: :exchange,
    websocket_message_buffer: :ws_message,
    websocket_session_buffer: :ws_session,
    test_execution_buffer: :test_execution
  }

  defstruct [
    :enabled,
    :metrics,
    :periodic_timer,
    :start_time,
    # Rolling window of queue samples as an :queue deque of
    # {timestamp_ms, queue_snapshot}. FIFO order: front = oldest.
    :queue_history,
    # Current length of queue_history. Tracked explicitly because :queue.len/1
    # is O(N); we need to check size every tick to enforce @queue_window_size.
    :queue_history_size,
    # Timer for periodic queue sampling
    :queue_sample_timer,
    # Track tenants that have been active (for broadcasting zeros when idle)
    :active_tenants,
    # Timer for the periodic DB flush. Tracked (rather than fire-and-forget)
    # so that anything which restarts the measurement window — enable, reset,
    # a manual flush — also restarts the interval. Without that, the next
    # periodic tick lands at an arbitrary point inside the fresh window and
    # writes a row covering a few hundred milliseconds instead of a minute.
    # `reschedule_flush/1` is the ONLY way it is set, and it always leaves a
    # live timer behind, so the "always reschedule" robustness of the previous
    # fire-and-forget scheme is preserved.
    :flush_timer,
    # Last-seen value of StreamBudget's since-boot reclaim counter. The system
    # row stores the per-interval DELTA; seeded from the live counter at
    # startup so the first flush after a restart reports what happened in that
    # interval, not the whole boot history.
    last_reclaimed: 0,
    # Previous `:scheduler_wall_time_all` reading. Scheduler utilisation is a
    # delta between two readings, so the first tick after a start, an enable or
    # a reset can only lay down a baseline — see `InstanceHealth.sample_cpu/2`.
    scheduler_prev: nil,
    # Previous cumulative reductions reading, the same contract as
    # `scheduler_prev`: dropped wherever that is, so a gap is never charged to
    # a window (`InstanceHealth.sample_reductions/1`).
    reductions_prev: nil,
    # `{bytes, :container | :host}` — the memory limit this runtime is bound
    # by. Refreshed once per flush rather than per tick: a cgroup limit changes
    # on the order of deployments, and the read is a sysfs open.
    memory_ceiling: nil,
    # The latest raw instance-health readings, kept outside the minute window.
    # The window holds min/avg/max for history; this holds "right now" for the
    # live tile, and the two must not be confused — a gauge's max is the
    # minute's peak, not the current value.
    last_instance_sample: nil,
    # The assembled live sample, published by the 5s tick and read back by
    # `instance_health/0`. Cached rather than recomputed per caller so the
    # broadcast payload and a direct read can never disagree.
    instance_health_last: nil,
    # When true, periodic flush skips reset so metrics accumulate (for load testing)
    hold_metrics: false
  ]

  @doc """
  The exhaustive list of telemetry events this aggregator subscribes to.

  Public so `subscribed_events_test.exs` can hold it to
  `contracts/telemetry_events.md`: an event here without a live emitter, or a
  contract event missing here, fails that test.
  """
  @spec subscribed_events() :: [[atom()]]
  def subscribed_events, do: @subscribed_events

  # ------------------------------------------------------------------
  # Public API
  # ------------------------------------------------------------------

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: @name)
  end

  @doc "Enable metrics collection"
  def enable do
    case ensure_started() do
      :disabled -> :disabled
      :ok -> GenServer.call(@name, :enable)
    end
  end

  @doc "Disable metrics collection and clear data"
  def disable do
    case ensure_started() do
      :disabled -> :disabled
      :ok -> GenServer.call(@name, :disable)
    end
  end

  @doc """
  Reset metrics without disabling.
  Flushes current metrics to the database before resetting.
  """
  def reset do
    case ensure_started() do
      :disabled -> :disabled
      :ok -> GenServer.call(@name, :reset, 30_000)
    end
  end

  @doc """
  Hold metrics across periodic flushes (for load testing).
  When enabled, periodic flushes save to DB but don't reset in-memory metrics.
  This allows metrics to accumulate across multiple flush intervals.
  Call release_metrics/0 to return to normal behavior.
  """
  def hold_metrics do
    case ensure_started() do
      :disabled -> :disabled
      :ok -> GenServer.call(@name, :hold_metrics)
    end
  end

  @doc """
  Release held metrics and return to normal periodic reset behavior.
  """
  def release_metrics do
    case ensure_started() do
      :disabled -> :disabled
      :ok -> GenServer.call(@name, :release_metrics)
    end
  end

  @doc """
  Flush current metrics to the database without resetting.

  Writes one `PerformanceMetricSnapshot` per tenant that had samples, plus
  exactly one `SystemMetricSnapshot`. Returns `{:ok, count}` where count is
  the number of TENANT snapshots created (the system row is unconditional
  and not counted).
  """
  def flush_to_db do
    case ensure_started() do
      :disabled -> {:ok, 0}
      :ok -> GenServer.call(@name, :flush_to_db, 30_000)
    end
  end

  @doc "Get the raw in-memory accumulator (`%{tenants: ..., system: ...}`)"
  def get_metrics do
    case ensure_started() do
      :disabled -> reset_metrics()
      :ok -> GenServer.call(@name, :get_metrics)
    end
  end

  @doc """
  Get metrics for a specific tenant combining DB snapshots and current in-memory data.

  ## Options
  - `:from` - Start time (DateTime), required
  - `:to` - End time (DateTime), optional, defaults to now
  - `:include_current` - Include current in-memory buffer, defaults to true
  - `:node` - Restrict to rows written by one node, or nil (default) for every
    node sharing this database

  Returns the aggregate map described in `data-model.md` §4: counts summed,
  averages and percentiles sample-weighted, plus a `*_worst` key per
  percentile carrying the worst single minute in the range.

  Narrowing to a node that is not this one also drops the current in-memory
  window: that buffer is THIS node's, so folding it into another node's
  aggregate would attribute local traffic to a machine that never served it.
  """
  def get_metrics_for_tenant(tenant_id, opts \\ []) do
    case ensure_started() do
      :disabled ->
        nil

      :ok ->
        from_time = Keyword.fetch!(opts, :from)
        to_time = Keyword.get(opts, :to)
        node = Keyword.get(opts, :node)

        include_current =
          Keyword.get(opts, :include_current, true) and own_node?(node)

        db_snapshots = load_db_snapshots(tenant_id, from_time, to_time, node)

        current =
          if include_current do
            GenServer.call(@name, {:get_tenant_metrics, tenant_id})
          else
            nil
          end

        db_snapshots
        |> aggregate_db_snapshots()
        |> merge_current_window(current)
        |> Map.merge(%{from_time: from_time, to_time: to_time})
    end
  end

  @doc """
  What each of a tenant's pipelines cost within a time range, one map per
  pipeline that applied or had an execution written in it, most matched
  first: `pipeline_id`, `pipeline_name` (the newest name a row of the
  range recorded, nil when none did), `matched`, `failed`,
  `executions_written`, and
  `request_avg`/`request_p95`/`response_avg`/`response_p95`, its steps'
  own time per side in µs, and `reductions_avg`/`reductions_p95`, its
  steps' reductions per exchange (a row written before them reads 0), and
  `outside`, the exchanges whose steps of it ran work outside the BEAM,
  which those reductions leave out. Averages are weighted by `matched`; each p95 is
  the worst minute's, since a percentile of the merged population cannot be
  rebuilt from per-minute ones.

  `step_timeouts` lists its steps that ran past their timeouts, one map per
  step, plugin, phase and `stopped_by` (`"killed"`: the watchdog killed the
  process running it; `"stopped"`: the step stopped at its timeout itself,
  or finished past it and its result was discarded) with its `count`, most
  first; `timeouts` is their total, `timeouts_killed` and
  `timeouts_stopped` its split. A killed step's exchange is not in
  `matched`: its pipeline's outcomes went with the killed process.

  `async_started` counts the runs its Async steps started;
  `async_refused` and `async_skipped` the Async steps that found no slot
  free (`Pipelines.AsyncRuns`) and failed with `async_full` or were
  skipped (`when_full`), and `async_full` their sum. `async_failed` counts
  the runs of its inline Async scopes that failed: such a run is an
  exchange of its own recorded as the pipeline's (`summary.async_by`), and
  is counted apart, in neither `matched` nor `failed`.

  Options as `get_metrics_for_tenant/2`: `:from` (required), `:to`,
  `:include_current` (this node's live window, default true) and `:node`.
  Returns `[]` when metrics are off.
  """
  def get_pipeline_metrics(tenant_id, opts \\ []) do
    case ensure_started() do
      :disabled ->
        []

      :ok ->
        from_time = Keyword.fetch!(opts, :from)
        to_time = Keyword.get(opts, :to)
        node = Keyword.get(opts, :node)
        include_current = Keyword.get(opts, :include_current, true) and own_node?(node)

        current =
          if include_current,
            do:
              @name
              |> GenServer.call({:get_pipeline_windows, tenant_id})
              |> Enum.map(fn {pipeline_id, window} ->
                Map.put(pipeline_snapshot_attrs(window), :pipeline_id, pipeline_id)
              end),
            else: []

        (load_pipeline_snapshots(tenant_id, from_time, to_time, node) ++ current)
        |> Enum.group_by(& &1.pipeline_id)
        |> Enum.map(fn {pipeline_id, rows} -> aggregate_pipeline_rows(pipeline_id, rows) end)
        |> Enum.sort_by(&{-&1.matched, &1.pipeline_id})
    end
  end

  @doc """
  One pipeline's activity over `from` .. now, for the expanded row on
  /pipelines (`PipelinesLive.PipelineHealth`): the `get_pipeline_metrics/2`
  aggregate of its rows (zeroes when it did not run), plus `buckets`, its
  `matched` and `failed` per `bucket_seconds` (default 3600), oldest
  first and with the empty ones, `from` rounded down to a bucket; they add
  up to `matched` and `failed`. This node's live minute is counted in the
  newest bucket. Reads only the
  pipeline's rows, every node's. `:disabled` when metrics are off: not
  licensed, or collection switched off (`disable/0`).

  Options: `:from` (required), `:bucket_seconds`.
  """
  @spec get_pipeline_activity(String.t(), String.t(), keyword()) :: map() | :disabled
  def get_pipeline_activity(tenant_id, pipeline_id, opts) do
    case ensure_started() do
      :disabled ->
        :disabled

      :ok ->
        from_time = Keyword.fetch!(opts, :from)
        bucket = Keyword.get(opts, :bucket_seconds, 3600)
        now = DateTime.utc_now()

        case GenServer.call(@name, {:get_pipeline_window, tenant_id, pipeline_id}) do
          {false, _window} ->
            :disabled

          {true, window} ->
            current =
              if window,
                do: [Map.put(pipeline_snapshot_attrs(window), :snapshot_at, now)],
                else: []

            pipeline_activity(tenant_id, pipeline_id, from_time, bucket, now, current)
        end
    end
  end

  defp pipeline_activity(tenant_id, pipeline_id, from_time, bucket, now, current) do
    rows = load_one_pipeline_snapshots(tenant_id, pipeline_id, from_time) ++ current
    first = div(DateTime.to_unix(from_time), bucket) * bucket
    last = div(DateTime.to_unix(now), bucket) * bucket
    # A row is read by its id (when it was flushed), placed by
    # `snapshot_at` (when its minute began): a minute begun before
    # `from` and flushed after it counts in the first bucket, so the
    # buckets add up to the totals.
    by_bucket = Enum.group_by(rows, &max(bucket_start(&1, bucket), first))

    buckets =
      for start <- first..last//bucket do
        in_bucket = Map.get(by_bucket, start, [])

        %{
          at: DateTime.from_unix!(start),
          matched: sum_field(in_bucket, :matched),
          failed: sum_field(in_bucket, :failed)
        }
      end

    pipeline_id
    |> aggregate_pipeline_rows(rows)
    |> Map.put(:buckets, buckets)
  end

  defp bucket_start(%{snapshot_at: %DateTime{} = at}, bucket),
    do: div(DateTime.to_unix(at), bucket) * bucket

  defp load_one_pipeline_snapshots(tenant_id, pipeline_id, from_time) do
    case PipelineMetricSnapshot.for_tenant_in_range(
           %{from_time: from_time, pipeline_id: pipeline_id},
           actor: AlterneraProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, rows} ->
        rows

      {:error, error} ->
        Logger.error(
          "Failed to load metric snapshots of pipeline #{pipeline_id} in tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp aggregate_pipeline_rows(pipeline_id, rows) do
    %{
      pipeline_id: pipeline_id,
      # Rows come oldest first, this node's live minute (which has no name)
      # last: the newest name recorded.
      pipeline_name:
        rows |> Enum.map(&Map.get(&1, :pipeline_name)) |> Enum.reject(&is_nil/1) |> List.last(),
      matched: sum_field(rows, :matched),
      failed: sum_field(rows, :failed),
      executions_written: sum_field(rows, :executions_written),
      request_avg: weighted_avg(rows, :request_avg, :matched),
      request_p95: max_field(rows, :request_p95),
      response_avg: weighted_avg(rows, :response_avg, :matched),
      response_p95: max_field(rows, :response_p95),
      reductions_avg: weighted_avg(rows, :reductions_avg, :matched),
      reductions_p95: max_field(rows, :reductions_p95),
      outside: sum_field(rows, :outside),
      async_started: sum_field(rows, :async_started),
      async_refused: sum_field(rows, :async_refused),
      async_skipped: sum_field(rows, :async_skipped),
      async_failed: sum_field(rows, :async_failed)
    }
    |> then(&Map.put(&1, :async_full, &1.async_refused + &1.async_skipped))
    |> put_step_timeouts(rows)
  end

  # The step timeouts of a pipeline's rows summed per step, plugin, phase
  # and how it was stopped, most first, with the total (`timeouts`) and its
  # split (`timeouts_killed`, `timeouts_stopped`). A row written before
  # step timeouts were counted has none.
  defp put_step_timeouts(aggregate, rows) do
    step_timeouts =
      rows
      |> Enum.flat_map(&(Map.get(&1, :step_timeouts) || []))
      |> Enum.group_by(&{&1["step_id"], &1["plugin"], &1["phase"], &1["stopped_by"]})
      |> Enum.map(fn {{step_id, plugin, phase, stopped_by}, group} ->
        %{
          step_id: step_id,
          plugin: plugin,
          phase: phase,
          stopped_by: stopped_by,
          count: Enum.reduce(group, 0, &(&1["count"] + &2))
        }
      end)
      |> Enum.sort_by(&{-&1.count, &1.step_id || "", &1.phase || "", &1.stopped_by})

    count = fn stopped_by ->
      step_timeouts
      |> Enum.filter(&(&1.stopped_by == stopped_by))
      |> Enum.map(& &1.count)
      |> Enum.sum()
    end

    Map.merge(aggregate, %{
      step_timeouts: step_timeouts,
      timeouts: Enum.reduce(step_timeouts, 0, &(&1.count + &2)),
      timeouts_killed: count.("killed"),
      timeouts_stopped: count.("stopped")
    })
  end

  defp load_pipeline_snapshots(tenant_id, from_time, to_time, node) do
    case PipelineMetricSnapshot.for_tenant_in_range(
           %{from_time: from_time, to_time: to_time},
           actor: AlterneraProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, rows} ->
        for_node(rows, node)

      {:error, error} ->
        Logger.error(
          "Failed to load pipeline metric snapshots for tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  @doc """
  Get metrics for all tenants within a time range, plus the installation-global
  figures from the system snapshot table.

  Tenant rows are SUMMED; the system table is read separately. Global counters
  are therefore counted once, not once per tenant (the defect this replaces).

  ## Options
  - `:from` - Start time (DateTime), required
  - `:to` - End time (DateTime), optional
  - `:node` - Restrict to rows written by one node, or nil (default) for every
    node sharing this database
  """
  def get_global_metrics(opts \\ []) do
    case ensure_started() do
      :disabled ->
        nil

      :ok ->
        from_time = Keyword.fetch!(opts, :from)
        to_time = Keyword.get(opts, :to)
        node = Keyword.get(opts, :node)

        include_current =
          Keyword.get(opts, :include_current, true) and own_node?(node)

        db_snapshots = from_time |> load_all_db_snapshots(to_time) |> for_node(node)
        system_snapshots = load_system_snapshots(from_time, to_time, node)

        current =
          if include_current do
            GenServer.call(@name, :get_global_window)
          else
            nil
          end

        db_snapshots
        |> aggregate_db_snapshots()
        |> merge_current_window(current)
        |> Map.merge(%{
          from_time: from_time,
          to_time: to_time,
          system: aggregate_system_snapshots(system_snapshots)
        })
    end
  end

  @doc """
  Installation-global metrics for a time range, read from the system snapshot
  table alone.

  `get_global_metrics/1` returns the same map under `:system`, but getting
  there means scanning every tenant's rows for the window as well. A
  tenant-scoped view still needs the front-door and recording figures, and
  those are installation-wide by nature — this reads only the handful of
  system rows (one per node per minute) to serve them.

  ## Options
  - `:from` - Start time (DateTime), required
  - `:to` - End time (DateTime), optional
  - `:node` - Restrict to rows written by one node, or nil (default) for every
    node sharing this database
  """
  def get_system_metrics(opts \\ []) do
    case ensure_started() do
      :disabled ->
        empty_system_metrics()

      :ok ->
        opts
        |> Keyword.fetch!(:from)
        |> load_system_snapshots(Keyword.get(opts, :to), Keyword.get(opts, :node))
        |> aggregate_system_snapshots()
    end
  end

  @doc """
  Every node that wrote a system snapshot in the window, sorted.

  This is the authority on "which instances exist" for a time range, and it
  reads the SYSTEM table on purpose: a system row is written on every flush
  while a node runs, whereas `performance_metric_snapshots.node` is nullable
  and was never backfilled, so a tenant with only pre-column rows would look
  like a single-node installation.

  ## Options
  - `:from` - Start time (DateTime), required
  - `:to` - End time (DateTime), optional
  """
  def list_nodes(opts \\ []) do
    case ensure_started() do
      :disabled ->
        []

      :ok ->
        opts
        |> Keyword.fetch!(:from)
        |> load_system_snapshots(Keyword.get(opts, :to))
        |> Enum.map(& &1.node)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.sort()
    end
  end

  @doc "Print a comprehensive performance report"
  def report do
    if enabled?() do
      pool_stats = pool_stats()
      metrics = get_metrics()
      queue_history = get_queue_history()

      IO.puts("\n" <> String.duplicate("=", 70))
      IO.puts("  PERFORMANCE METRICS REPORT")
      IO.puts(String.duplicate("=", 70))

      report_configuration()
      report_pool_stats(pool_stats)
      report_traffic(metrics)
      report_latency(metrics)
      report_outbound(metrics)
      report_websocket(metrics)
      report_front_doors(metrics)
      report_recording(metrics)
      report_db_queue(metrics)

      if queue_history.samples != [] do
        IO.puts("\n  QUEUE PRESSURE SUMMARY")
        IO.puts("  " <> String.duplicate("-", 40))
        report_queue_pressure_inline(queue_history.analysis)
      end

      IO.puts(String.duplicate("=", 70) <> "\n")
      :ok
    else
      IO.puts("\n" <> String.duplicate("=", 70))
      IO.puts("  PERFORMANCE METRICS DISABLED")
      IO.puts("  Requires PRO license or config :alternera_proxy, :features, %{metrics: true}")
      IO.puts(String.duplicate("=", 70) <> "\n")
      :disabled
    end
  end

  @doc "Get real-time pool statistics (useful during load testing)"
  def pool_stats do
    case ensure_started() do
      :disabled ->
        %{database: %{}, inbound: %{}, outbound: %{}}

      :ok ->
        %{
          database: get_database_pool_stats(),
          inbound: get_inbound_pool_stats(),
          outbound: get_outbound_pool_stats()
        }
    end
  end

  @doc "Start periodic reporting at the given interval (ms)"
  def start_periodic(interval_ms \\ 5000) do
    case ensure_started() do
      :disabled -> :disabled
      :ok -> GenServer.call(@name, {:start_periodic, interval_ms})
    end
  end

  @doc "Stop periodic reporting"
  def stop_periodic do
    case ensure_started() do
      :disabled -> :disabled
      :ok -> GenServer.call(@name, :stop_periodic)
    end
  end

  @doc """
  Get queue history for analysis.
  Returns samples from the last `window_ms` milliseconds (default: 60000ms = 60s).

  Returns a map with:
  - :samples - list of {timestamp_ms, snapshot} tuples
  - :analysis - computed statistics (min, max, avg, p95, etc.)
  """
  def get_queue_history(window_ms \\ 60_000) do
    case ensure_started() do
      :disabled -> %{samples: [], analysis: %{}}
      :ok -> GenServer.call(@name, {:get_queue_history, window_ms})
    end
  end

  @doc """
  Get a summary of queue pressure from the sampling window.
  Useful for understanding if queuing occurred during load.
  """
  def queue_pressure_summary do
    case get_queue_history() do
      %{samples: []} ->
        if enabled?() do
          IO.puts("No queue samples available. Call enable() first.")
        else
          IO.puts(
            "PerformanceMetrics disabled. Requires PRO license or config :alternera_proxy, :features, %{metrics: true}"
          )
        end

        :no_data

      %{samples: samples, analysis: analysis} ->
        print_queue_pressure_report(samples, analysis)
        :ok
    end
  end

  @doc """
  Returns a structured, JSON-serializable summary of the current accumulated
  metrics (installation-wide, all tenants merged).

  Used to capture server-side telemetry at the end of a load-test run
  (`Observatory.TestWorker`) and by `/api/test/metrics`.

  Returns `nil` if metrics collection is disabled.
  """
  def get_metrics_summary do
    case ensure_started() do
      :disabled ->
        nil

      :ok ->
        @name
        |> GenServer.call(:get_metrics)
        |> build_metrics_summary()
    end
  end

  defp build_metrics_summary(%{tenants: tenants, system: system}) do
    merged = merge_tenant_windows(Map.values(tenants))

    %{
      "traffic" => %{
        "total_requests" => merged.total_requests,
        "http1_requests" => merged.http1_requests,
        "http2_requests" => merged.http2_requests,
        "responses_1xx" => merged.responses_1xx,
        "responses_2xx" => merged.responses_2xx,
        "responses_3xx" => merged.responses_3xx,
        "responses_4xx" => merged.responses_4xx,
        "responses_5xx" => merged.responses_5xx
      },
      "timing" => %{
        "total_request" => summarize_timing(merged.latency),
        "checkout" => summarize_timing(merged.checkout),
        "h2_acquire" => summarize_timing(merged.h2_acquire),
        "ssl_handshake" => summarize_timing(merged.ssl_handshake),
        "upstream_handshake" => summarize_timing(merged.upstream_handshake),
        "authentication" => summarize_timing(merged.overhead_auth),
        "pipelines" => summarize_timing(merged.overhead_routing),
        "test_matching" => summarize_timing(merged.overhead_test_matching),
        "ws_upgrade" => summarize_timing(merged.ws_upgrade)
      },
      "outbound" => %{
        "h2_connections_opened" => merged.h2_connections_opened,
        "h2_connections_closed" => merged.h2_connections_closed,
        "h2_connection_failures" => merged.h2_connection_failures,
        "h2_streams_opened" => merged.h2_streams_opened,
        "h2_streams_refused" => merged.h2_streams_refused,
        "h2_bridge_allowed" => merged.h2_bridge_allowed,
        "h2_bridge_refused" => merged.h2_bridge_refused,
        "h2_send_queue_overflows" => merged.h2_send_queue_overflows,
        "checkout_full_count" => merged.checkout_full_count,
        "pool_drain_failures" => merged.pool_drain_failures
      },
      "websocket" => %{
        "sessions_opened" => merged.ws_sessions_opened,
        "sessions_closed" => merged.ws_sessions_closed,
        "upgrade_failures" => merged.ws_upgrade_failures,
        "messages_c2u" => merged.ws_messages_c2u,
        "messages_u2c" => merged.ws_messages_u2c,
        "bytes_c2u" => merged.ws_bytes_c2u,
        "bytes_u2c" => merged.ws_bytes_u2c
      },
      "front_doors" => %{
        "secure_handshakes" => system.secure_handshakes,
        "secure_refusals" => system.secure_refusals,
        "preamble_ok" => system.preamble_ok,
        "preamble_refused" => system.preamble_refused,
        "client_cert_refusals" => system.client_cert_refusals,
        "plaintext_refusals" => system.plaintext_refusals,
        "reverse_accepts" => system.reverse_accepts,
        "reverse_handshake_refusals" => system.reverse_handshake_refusals,
        "reverse_refusals_unattributed" => system.reverse_unattributed_refusals,
        "tenant_front_door_refusals" => merged.front_door_refusals,
        "tenant_reverse_handshakes" => merged.reverse_handshakes,
        "tenant_quota_rejections" => merged.tenant_quota_rejections,
        "admission_rejected" => system.admission_rejected,
        "accept_worker_rejected" => system.accept_worker_rejected,
        "secure_handshake_timing" => summarize_timing(system.secure_handshake),
        "reverse_handshake_timing" => summarize_timing(merged.reverse_handshake)
      },
      "recording" => %{
        "errors" => system.recording_errors,
        "depth" =>
          Map.new(system.depth, fn {prefix, gauge} ->
            {to_string(prefix), fold_gauge(gauge)}
          end)
      },
      "db" => %{
        "queue_time" => summarize_timing(system.db_queue),
        "traffic_queue_time" => summarize_timing(system.db_traffic_queue),
        "main_queue_timeouts" => system.db_main_queue_timeouts,
        "traffic_queue_timeouts" => system.db_traffic_queue_timeouts,
        "traffic_pool_queue" => fold_gauge(system.db_traffic_pool_queue)
      }
    }
  end

  defp summarize_timing(empty) when empty == [] or empty == %{}, do: nil

  defp summarize_timing(values) do
    stats = calculate_stats(values)

    %{
      "avg" => Float.round(stats.avg, 2),
      "p50" => stats.p50,
      "p95" => stats.p95,
      "p99" => stats.p99,
      "max" => stats.max,
      "count" => stats.count
    }
  end

  # ------------------------------------------------------------------
  # GenServer Implementation
  # ------------------------------------------------------------------

  @impl true
  def init(_opts) do
    # Respect the operator's persisted enable/disable across restarts: this
    # process lives in a one_for_one supervisor, so a crash-restart is
    # invisible (no listener blip) and must not silently re-enable metrics
    # an operator explicitly turned off. Defaults to enabled.
    enabled = persisted_enabled?()

    if enabled, do: attach_handlers()

    # Idempotent, and required before `:scheduler_wall_time_all` returns
    # anything at all. Done unconditionally: an operator enabling metrics later
    # should not have to wait for a VM flag to take effect.
    InstanceHealth.enable_scheduler_wall_time()

    # Lower fullsweep_after so this process reclaims binary references more
    # often. Default is 65535 minor GCs before a fullsweep — too high for a
    # process that accumulates binary tenant-id keys between flushes.
    Process.flag(:fullsweep_after, 20)

    queue_timer =
      if enabled, do: Process.send_after(self(), :sample_queues, @queue_sample_interval_ms)

    flush_timer = schedule_flush()
    schedule_pool_stats_broadcast()

    state = %__MODULE__{
      enabled: enabled,
      flush_timer: flush_timer,
      metrics: rotate_window_metrics(),
      periodic_timer: nil,
      start_time: System.monotonic_time(:millisecond),
      queue_history: :queue.new(),
      queue_history_size: 0,
      queue_sample_timer: queue_timer,
      active_tenants: MapSet.new(),
      last_reclaimed: StreamBudget.total_reclaimed(),
      memory_ceiling: InstanceHealth.memory_ceiling()
    }

    Logger.info("PerformanceMetrics started - flush every #{div(@flush_interval_ms, 1000)}s")

    {:ok, state}
  end

  @impl true
  def handle_call(:enable, _from, state) do
    persist_enabled(true)

    # Detach first to prevent duplicate handlers
    detach_handlers()
    MetricsAccumulator.clear()
    attach_handlers()

    InstanceHealth.enable_scheduler_wall_time()

    queue_timer = Process.send_after(self(), :sample_queues, @queue_sample_interval_ms)

    new_state = %{
      state
      | enabled: true,
        metrics: reset_metrics(),
        start_time: System.monotonic_time(:millisecond),
        queue_history: :queue.new(),
        queue_history_size: 0,
        queue_sample_timer: queue_timer,
        # Whatever the counters did while collection was off is not this
        # window's utilisation. Drop the baseline so the next tick lays down a
        # fresh one instead of differencing across the gap.
        scheduler_prev: nil,
        reductions_prev: nil,
        flush_timer: reschedule_flush(state)
    }

    Logger.info("PerformanceMetrics enabled (with queue sampling)")
    {:reply, :ok, new_state}
  end

  def handle_call(:disable, _from, state) do
    persist_enabled(false)

    detach_handlers()

    if state.periodic_timer, do: Process.cancel_timer(state.periodic_timer)
    if state.queue_sample_timer, do: Process.cancel_timer(state.queue_sample_timer)

    # The flush timer keeps running (so re-enabling needs no re-arming), but a
    # tick while disabled writes nothing at all — see the :flush_to_db_periodic
    # clause. Any metrics collected up to this point are flushed right here.

    state = absorb(state)
    {count, snapshots, _updated_active_tenants, reclaimed_now} = do_flush(state)

    if count > 0 do
      Logger.info("PerformanceMetrics disabled: flushed #{count} tenant snapshots to DB")
      broadcast_metrics_snapshot(snapshots)
    else
      Logger.info("PerformanceMetrics disabled")
    end

    new_state = %{
      state
      | enabled: false,
        metrics: reset_metrics(),
        periodic_timer: nil,
        queue_sample_timer: nil,
        active_tenants: MapSet.new(),
        last_reclaimed: reclaimed_now,
        scheduler_prev: nil,
        reductions_prev: nil
    }

    {:reply, :ok, new_state}
  end

  def handle_call(:reset, _from, state) do
    state = absorb(state)
    {count, snapshots, updated_active_tenants, reclaimed_now} = do_flush(state)

    Logger.debug("PerformanceMetrics reset: flushed #{count} tenant snapshots to DB")

    if snapshots != [], do: broadcast_metrics_snapshot(snapshots)

    new_state = %{
      state
      | metrics: rotate_window_metrics(),
        start_time: System.monotonic_time(:millisecond),
        active_tenants: updated_active_tenants,
        last_reclaimed: reclaimed_now,
        scheduler_prev: nil,
        reductions_prev: nil,
        flush_timer: reschedule_flush(state)
    }

    {:reply, :ok, new_state}
  end

  def handle_call(:hold_metrics, _from, state) do
    Logger.info("PerformanceMetrics: holding metrics (periodic flush will not reset)")
    {:reply, :ok, %{state | hold_metrics: true}}
  end

  def handle_call(:release_metrics, _from, state) do
    Logger.info("PerformanceMetrics: releasing metrics (periodic flush will reset)")
    {:reply, :ok, %{state | hold_metrics: false}}
  end

  def handle_call(:flush_to_db, _from, state) do
    # Manual flush: write, then reset — same as the periodic flush, so a
    # periodic tick landing just after a manual one doesn't duplicate the rows.
    #
    # Under `hold_metrics` the rows are still written but the window is NOT
    # reset: a load-test run asked to accumulate, and a manual flush silently
    # clearing that accumulation would defeat the reason it was turned on.
    state = absorb(state)
    {count, snapshots, updated_active_tenants, reclaimed_now} = do_flush(state)

    if snapshots != [], do: broadcast_metrics_snapshot(snapshots)

    new_state =
      if state.hold_metrics do
        %{
          state
          | active_tenants: updated_active_tenants,
            last_reclaimed: reclaimed_now,
            memory_ceiling: InstanceHealth.memory_ceiling()
        }
      else
        %{
          state
          | metrics: rotate_window_metrics(),
            start_time: System.monotonic_time(:millisecond),
            active_tenants: updated_active_tenants,
            last_reclaimed: reclaimed_now,
            flush_timer: reschedule_flush(state)
        }
      end

    {:reply, {:ok, count}, new_state}
  end

  def handle_call(:instance_health, _from, state) do
    {:reply, state.instance_health_last, state}
  end

  def handle_call(:get_metrics, _from, state) do
    state = absorb(state)
    {:reply, state.metrics, state}
  end

  def handle_call(:get_global_window, _from, state) do
    state = absorb(state)
    {:reply, merge_tenant_windows(Map.values(state.metrics.tenants)), state}
  end

  def handle_call({:get_tenant_metrics, tenant_id}, _from, state) do
    state = absorb(state)
    {:reply, Map.get(state.metrics.tenants, tenant_id), state}
  end

  def handle_call({:get_pipeline_window, tenant_id, pipeline_id}, _from, state) do
    state = absorb(state)
    {:reply, {state.enabled, Map.get(state.metrics.pipelines, {tenant_id, pipeline_id})}, state}
  end

  def handle_call({:get_pipeline_windows, tenant_id}, _from, state) do
    state = absorb(state)

    windows =
      for {{^tenant_id, pipeline_id}, window} <- state.metrics.pipelines,
          into: %{},
          do: {pipeline_id, window}

    {:reply, windows, state}
  end

  def handle_call({:start_periodic, interval_ms}, _from, state) do
    if state.periodic_timer, do: Process.cancel_timer(state.periodic_timer)

    timer = Process.send_after(self(), :periodic_report, interval_ms)
    {:reply, :ok, %{state | periodic_timer: timer}}
  end

  def handle_call(:stop_periodic, _from, state) do
    if state.periodic_timer, do: Process.cancel_timer(state.periodic_timer)

    {:reply, :ok, %{state | periodic_timer: nil}}
  end

  def handle_call({:get_queue_history, window_ms}, _from, state) do
    now = System.monotonic_time(:millisecond)
    cutoff = now - window_ms

    # Filter to samples within the window. :queue.to_list/1 yields samples in
    # FIFO (chronological) order, matching what the analyzer expects.
    samples =
      state.queue_history
      |> :queue.to_list()
      |> Enum.filter(fn {ts, _} -> ts >= cutoff end)

    analysis = analyze_queue_samples(samples)

    {:reply, %{samples: samples, analysis: analysis}, state}
  end

  @impl true
  def handle_info(:periodic_report, state) do
    if state.enabled do
      print_periodic_stats()
      timer = Process.send_after(self(), :periodic_report, 5000)
      {:noreply, %{state | periodic_timer: timer}}
    else
      {:noreply, %{state | periodic_timer: nil}}
    end
  end

  def handle_info(:sample_queues, state) do
    if state.queue_sample_timer do
      now = System.monotonic_time(:millisecond)
      snapshot = capture_queue_snapshot()

      # The rolling queue_history below is in-memory and 60s wide, so every
      # backlog this tick measures — the leading indicators of a saturated
      # recording path, a starved connection pool, a stalled acceptor — used
      # to vanish before anyone could look at it after the fact. Fold them
      # into the window that gets persisted.
      state = update_in(state.metrics.system, &fold_system_gauges(&1, snapshot))
      state = fold_instance_gauges(state)

      # Enqueue newest at rear; drop oldest from front once we exceed the
      # window. Using :queue (two-list deque) + explicit size counter avoids
      # the O(N) list copy the prior Enum.take/2 did on every tick.
      queued = :queue.in({now, snapshot}, state.queue_history)

      {new_history, new_size} =
        if state.queue_history_size + 1 > @queue_window_size do
          {:queue.drop(queued), state.queue_history_size}
        else
          {queued, state.queue_history_size + 1}
        end

      timer = Process.send_after(self(), :sample_queues, @queue_sample_interval_ms)

      {:noreply,
       %{
         state
         | queue_history: new_history,
           queue_history_size: new_size,
           queue_sample_timer: timer
       }}
    else
      {:noreply, state}
    end
  end

  # Collection is off: the handlers are detached, so every counter is zero and
  # `do_flush/1` would write a system row per minute claiming the node saw no
  # traffic — a fabricated timeline for as long as an operator leaves metrics
  # disabled. `disable` already flushed whatever had been collected, so there
  # is nothing here to lose. (In the test suite this is also what stops the
  # singleton dripping a row into whichever sandbox connection is shared at
  # the time.)
  def handle_info(:flush_to_db_periodic, %__MODULE__{enabled: false} = state) do
    {:noreply, %{state | flush_timer: reschedule_flush(state)}}
  end

  def handle_info(:flush_to_db_periodic, state) do
    # Use try/rescue to ensure we ALWAYS reschedule, even if flush fails.
    # A handler that raises is detached by :telemetry, which would leave the
    # aggregator enabled and counting nothing until a restart.
    ensure_handlers_attached()

    new_state =
      try do
        state = absorb(state)
        {count, snapshots, updated_active_tenants, reclaimed_now} = do_flush(state)

        if snapshots != [] do
          Logger.debug(
            "PerformanceMetrics periodic flush: saved #{count} snapshots, " <>
              "broadcasting #{Enum.count(snapshots)} updates"
          )

          broadcast_metrics_snapshot(snapshots)
        end

        # When hold_metrics is true (for load testing), skip reset to accumulate data
        if state.hold_metrics do
          %{
            state
            | active_tenants: updated_active_tenants,
              last_reclaimed: reclaimed_now,
              memory_ceiling: InstanceHealth.memory_ceiling()
          }
        else
          %{
            state
            | metrics: rotate_window_metrics(),
              start_time: System.monotonic_time(:millisecond),
              active_tenants: updated_active_tenants,
              last_reclaimed: reclaimed_now
          }
        end
      rescue
        error ->
          Logger.error("PerformanceMetrics periodic flush failed: #{inspect(error)}")
          # Always reset metrics even on failure to prevent unbounded memory growth.
          # Lost metrics are acceptable; an OOM crash is not.
          %{
            state
            | metrics: rotate_window_metrics(),
              start_time: System.monotonic_time(:millisecond)
          }
      end

    # ALWAYS schedule the next flush, regardless of success or failure. This is
    # the robust pattern used by other schedulers (temp_file_cleanup,
    # passthrough_stats).
    new_state = %{new_state | flush_timer: reschedule_flush(new_state)}

    # Force a fullsweep after reset: the sample lists hold millions of numbers
    # and binary tenant-id keys, and minor GC doesn't reclaim shared-heap
    # binaries. Without this, binary memory grows over days of uptime.
    unless state.hold_metrics do
      :erlang.garbage_collect(self(), [{:type, :major}])
    end

    {:noreply, new_state}
  end

  def handle_info(:broadcast_pool_stats, state) do
    # Use try/catch (not just try/rescue) to handle both exceptions AND exits.
    # GenServer.call timeouts raise an :exit signal, not an Elixir exception,
    # so rescue alone would not catch them — causing PerformanceMetrics to crash.
    state =
      try do
        # Broadcast to tenants VIEWING the metrics tab, not just those with
        # traffic — an idle tenant's tab still needs the live pool tables.
        tenant_ids = StreamBuffer.get_tenants_with_active_subscribers(:pool_stats)

        # Nothing to record and nobody watching: don't walk the registries at
        # all. Sampling on a disabled aggregator would be work an operator
        # explicitly turned off.
        if state.enabled or tenant_ids != [] do
          # Sample ONCE and fold before broadcasting: the fold is what history
          # is made of, and it must not depend on somebody having the Metrics
          # tab open. The broadcast stays subscriber-gated.
          samples = sample_pool_gauges()
          state = absorb(state)
          new_state = if state.enabled, do: fold_tenant_gauges(state, samples), else: state
          new_state = fold_instance_5s(new_state, samples)

          broadcast_pool_stats(
            tenant_ids,
            new_state.metrics,
            samples,
            new_state.instance_health_last
          )

          new_state
        else
          state
        end
      rescue
        error ->
          Logger.error("PerformanceMetrics pool stats broadcast failed: #{inspect(error)}")
          state
      catch
        :exit, reason ->
          Logger.warning(
            "PerformanceMetrics pool stats broadcast exited (StreamBuffer overloaded?): #{inspect(reason)}"
          )

          state
      end

    schedule_pool_stats_broadcast()

    {:noreply, state}
  end

  def handle_info({:telemetry_event, event_name, measurements, metadata}, state) do
    if state.enabled do
      metrics = record_metric(state.metrics, event_name, measurements, metadata)
      {:noreply, %{state | metrics: metrics}}
    else
      {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ------------------------------------------------------------------
  # Pool Stats Functions
  # ------------------------------------------------------------------

  defp get_database_pool_stats do
    repos = [
      {:main, AlterneraProxy.Repo},
      {:traffic, AlterneraProxy.TrafficRepo}
    ]

    Enum.map(repos, fn {name, repo} ->
      stats = get_repo_stats(repo)
      {name, stats}
    end)
    |> Map.new()
  end

  defp get_repo_stats(repo) do
    # Get pool pid from repo's supervisor children
    [{_, pool_pid, _, _}] = Supervisor.which_children(repo)

    # Get connection metrics from DBConnection
    metrics = DBConnection.get_connection_metrics(pool_pid)

    # Aggregate the metrics
    Enum.reduce(metrics, %{ready: 0, queue: 0}, fn m, acc ->
      %{
        ready: acc.ready + Map.get(m, :ready_conn_count, 0),
        queue: acc.queue + Map.get(m, :checkout_queue_length, 0)
      }
    end)
  rescue
    e ->
      Logger.debug("Failed to get repo stats: #{inspect(e)}")
      %{ready: :error, queue: :error}
  end

  defp get_inbound_pool_stats do
    workers = AcceptWorkerSupervisor.worker_info()

    total_queue =
      workers
      |> Enum.filter(&(&1.status == :running))
      |> Enum.map(& &1.message_queue_len)
      |> Enum.sum()

    active_connections = ConnectionTracker.count()

    %{
      worker_count: length(workers),
      active_workers: Enum.count(workers, &(&1.status == :running)),
      total_message_queue: total_queue,
      active_connections: active_connections
    }
  rescue
    e ->
      Logger.debug("Failed to get inbound stats: #{inspect(e)}")
      %{worker_count: :error}
  end

  # Pool registries differ by path: the legacy pools register under an
  # atom name (resolved via `Process.whereis/1`), while the streaming
  # H1/H2 pools report their PID directly as `pool_name`
  # (`Streaming.PoolStats` sets `pool_name: p.pid`). `Process.whereis/1`
  # raises `ArgumentError` on a non-atom, which crashed the 5s pool-stats
  # broadcast for every streaming pool. Normalize both to a live pid (or
  # nil) so the collectors below can call `Process.info` / `:sys.get_state`.
  defp pool_pid(name) when is_atom(name) and not is_nil(name), do: Process.whereis(name)
  defp pool_pid(pid) when is_pid(pid), do: if(Process.alive?(pid), do: pid, else: nil)
  defp pool_pid(_), do: nil

  defp get_outbound_pool_stats do
    pool_stats = PoolStats.get_stats()

    # Get NimblePool stats for each pool if possible
    pools_with_stats =
      Enum.map(pool_stats.pools, fn pool ->
        pool_name = pool.pool_name

        # Try to get NimblePool process info
        case pool_pid(pool_name) do
          nil ->
            Map.put(pool, :status, :dead)

          pid ->
            case Process.info(pid, [:message_queue_len, :memory]) do
              nil ->
                Map.put(pool, :status, :dead)

              info ->
                pool
                |> Map.put(:status, :alive)
                |> Map.put(:message_queue_len, Keyword.get(info, :message_queue_len, 0))
                |> Map.put(:memory, Keyword.get(info, :memory, 0))
            end
        end
      end)

    total_queue =
      pools_with_stats
      |> Enum.filter(&(&1.status == :alive))
      |> Enum.map(&Map.get(&1, :message_queue_len, 0))
      |> Enum.sum()

    %{
      pool_count: pool_stats.pool_count,
      total_message_queue: total_queue,
      pools: pools_with_stats
    }
  rescue
    e ->
      Logger.debug("Failed to get outbound pool stats: #{inspect(e)}")
      %{pool_count: :error}
  end

  # ------------------------------------------------------------------
  # Accumulator state (data-model.md §3)
  #
  # `%{tenants: %{tenant_id => window}, system: window}`. A tenant window is
  # created lazily on that tenant's first event, so an installation with 500
  # configured tenants and 3 active ones holds 3 windows, not 500.
  # ------------------------------------------------------------------

  # A new window. The accumulator's histogram rows, like its counters, are
  # taken by each drain, so what it holds belongs to whichever window absorbs
  # it next.
  defp rotate_window_metrics, do: reset_metrics()

  defp reset_metrics do
    %{tenants: %{}, system: new_system_window(), pipelines: %{}}
  end

  # One pipeline's minute (`PipelineMetricSnapshot`): exchanges it applied
  # to and how many of its executions failed and were written, with its
  # steps' own time per side, their reductions, and its steps that ran
  # past their timeouts (`{step_id, plugin, phase, stopped_by} => count`),
  # and its Async steps' runs started, refused and skipped, and its inline
  # Async scopes' runs that failed.
  defp new_pipeline_window do
    %{
      matched: 0,
      failed: 0,
      executions_written: 0,
      async_started: 0,
      async_refused: 0,
      async_skipped: 0,
      async_failed: 0,
      request: %{},
      response: %{},
      reductions: %{},
      # Exchanges whose steps of this pipeline ran work outside the BEAM,
      # which `reductions` leaves out.
      outside: 0,
      step_timeouts: %{}
    }
  end

  defp new_tenant_window do
    %{
      total_requests: 0,
      http1_requests: 0,
      http2_requests: 0,
      responses_1xx: 0,
      responses_2xx: 0,
      responses_3xx: 0,
      responses_4xx: 0,
      responses_5xx: 0,
      # Per-second request buckets → max_requests_per_second at flush.
      rps_buckets: %{},
      latency: %{},
      checkout: %{},
      checkout_full_count: 0,
      pool_drain_failures: 0,
      h2_acquire: %{},
      ssl_handshake: [],
      overhead_auth: %{},
      overhead_routing: %{},
      overhead_test_matching: %{},
      h2_connections_opened: 0,
      h2_connections_closed: 0,
      h2_connection_failures: 0,
      h2_streams_opened: 0,
      h2_streams_refused: 0,
      h2_bridge_allowed: 0,
      h2_bridge_refused: 0,
      h2_send_queue_overflows: 0,
      ws_sessions_opened: 0,
      ws_sessions_closed: 0,
      ws_upgrade_failures: 0,
      ws_upgrade: [],
      ws_messages_c2u: 0,
      ws_messages_u2c: 0,
      ws_bytes_c2u: 0,
      ws_bytes_u2c: 0,
      front_door_refusals: 0,
      # Reverse-proxy TLS: a completed handshake matched SNI to one of this
      # tenant's sites and served that site's certificate, so it IS the
      # tenant's cost. Accepts and handshake refusals stay installation-wide —
      # those fire before any site resolves.
      reverse_handshakes: 0,
      reverse_handshake: [],
      # Connections refused because this tenant was at max_concurrent_connections.
      tenant_quota_rejections: 0,
      # Outbound TLS negotiation with upstreams (the inbound twin is
      # `ssl_handshake`, which is the CONNECT interception handshake).
      upstream_handshake: [],
      # What the pipelines cost: every served exchange one applied to (an
      # exact count, the weight of the four series), its `pipeline_time` in
      # three parts as histograms (`MetricsAccumulator.histogram/4`), the
      # part of request and response its steps waited on outbound calls
      # (`outbound`), and the execution rows written.
      pipeline_exchanges: 0,
      pipeline_match: %{},
      pipeline_request: %{},
      pipeline_response: %{},
      pipeline_outbound: %{},
      # The reductions the steps spent per exchange (not a time).
      pipeline_reductions: %{},
      # Exchanges whose steps ran work outside the BEAM, which the
      # reductions leave out (`Plugin.Provisional.Reductions.add_outside/2`).
      pipeline_outside: 0,
      pipeline_executions_written: 0,
      # Pool occupancy and stream-budget usage, sampled on the 5s pool tick.
      # Registered outlives live until the idle timeout, so the pair together
      # shows churn that neither number shows alone.
      pool_hosts: new_gauge(),
      pool_http1_live: new_gauge(),
      pool_http1_registered: new_gauge(),
      pool_http2_live: new_gauge(),
      pool_http2_registered: new_gauge(),
      stream_budget_active: new_gauge(),
      stream_budget_budget: new_gauge()
    }
  end

  defp new_system_window do
    %{
      secure_handshakes: 0,
      secure_handshake: [],
      secure_refusals: 0,
      preamble_ok: 0,
      preamble_refused: 0,
      client_cert_refusals: 0,
      plaintext_refusals: 0,
      reverse_accepts: 0,
      reverse_handshake_refusals: 0,
      reverse_unattributed_refusals: 0,
      admission_rejected: 0,
      accept_worker_rejected: 0,
      db_queue: %{},
      db_traffic_queue: %{},
      db_main_queue_timeouts: 0,
      db_traffic_queue_timeouts: 0,
      db_traffic_pool_queue: new_gauge(),
      db_main_pool_queue: new_gauge(),
      # Where work piles up, sampled on the same 500ms tick as the DB pools.
      # The tick already computed all three for the in-memory 60s ring; folding
      # them here is what lets an operator see a backlog after it drained.
      inbound_queue: new_gauge(),
      outbound_http1_queue: new_gauge(),
      outbound_http2_streams: new_gauge(),
      # Adaptive systems: the H2 inbound window follows available RAM, so the
      # two are only interpretable side by side.
      h2_window_bytes: new_gauge(),
      memory_available: new_gauge(),
      memory_total_bytes: 0,
      # The held-bytes budget (`Proxy.HeldBytesBudget`): what pipelines'
      # bodies and steps hold against the limit in force, and its waiting
      # line; the minute's waits and refusals are taken from the budget at
      # the flush (`HeldBytesBudget.take_interval/1`).
      held_memory_held: new_gauge(),
      held_memory_limit: new_gauge(),
      held_memory_waiting: new_gauge(),
      # Instance health (036) — the runtime's own load.
      cpu_normal: new_gauge(),
      cpu_dirty_cpu: new_gauge(),
      cpu_dirty_io: new_gauge(),
      load_per_core: new_gauge(),
      # Reductions the node ran in the window, summed tick by tick. A count,
      # not a gauge: the minute's rate and its cost per request are both this
      # divided by something.
      reductions: 0,
      beam_memory_total: new_gauge(),
      beam_memory_processes: new_gauge(),
      beam_memory_binary: new_gauge(),
      beam_memory_ets: new_gauge(),
      port_count: new_gauge(),
      socket_ports: new_gauge(),
      process_count: new_gauge(),
      # Last-value readings rather than gauges: a limit and a core count are
      # configuration, not something that varies within a minute.
      cpu_count: 0,
      port_limit: 0,
      process_limit: 0,
      depth: Map.new(Map.values(@buffer_prefixes), &{&1, new_gauge()}),
      recording_errors: 0
    }
  end

  # Gauges are folded as they arrive rather than retained as samples: the 1s
  # depth sampler would otherwise hold 60 values per buffer per minute for no
  # gain — min/avg/max is the whole contract.
  defp new_gauge, do: %{min: nil, max: 0, sum: 0, count: 0}

  defp fold_gauge(%{count: 0}), do: %{min: 0, avg: 0.0, max: 0}

  defp fold_gauge(%{min: min, max: max, sum: sum, count: count}) do
    %{min: min || 0, avg: sum / count, max: max}
  end

  defp bump_gauge(gauge, value) do
    %{
      min: if(gauge.min == nil, do: value, else: min(gauge.min, value)),
      max: max(gauge.max, value),
      sum: gauge.sum + value,
      count: gauge.count + 1
    }
  end

  defp bump(window, key, value), do: Map.update!(window, key, &bump_gauge(&1, value))

  # A gauge nobody sampled has no minimum. Returning 0 would be a measurement
  # on these series — "the H2 window collapsed", "no RAM left", "the stream
  # budget is exhausted" — so the column stays nil instead.
  defp gauge_min_or_nil(%{count: 0}), do: nil
  defp gauge_min_or_nil(gauge), do: gauge.min

  # Twins of the above for series where a 0 would be a claim rather than a
  # reading. An unsampled percentage is not "idle".
  defp gauge_avg_or_nil(%{count: 0}), do: nil
  defp gauge_avg_or_nil(gauge), do: fold_gauge(gauge).avg

  defp gauge_max_or_nil(%{count: 0}), do: nil
  defp gauge_max_or_nil(gauge), do: gauge.max / 1.0

  defp fold_system_gauges(system, snapshot) do
    system
    |> bump(:db_traffic_pool_queue, snapshot.db_traffic)
    |> bump(:db_main_pool_queue, snapshot.db_main)
    |> bump(:inbound_queue, snapshot.inbound)
    |> bump(:outbound_http1_queue, snapshot.outbound_http1)
    |> bump(:outbound_http2_streams, snapshot.outbound_http2_streams)
    |> bump(:h2_window_bytes, FlowControlConfig.effective_window_bytes())
    |> fold_memory(MemoryPressure.read_system_memory())
    |> fold_held_memory(HeldBytesBudget.stats())
  end

  # A budget that is off (limit 0) has nothing to plot.
  defp fold_held_memory(system, %{limit_bytes: 0}), do: system

  defp fold_held_memory(system, stats) do
    system
    |> bump(:held_memory_held, stats.held_bytes)
    |> bump(:held_memory_limit, stats.limit_bytes)
    |> bump(:held_memory_waiting, Map.get(stats, :waiting, 0))
  end

  # Reads the runtime's own load and folds it into the same minute window the
  # queue gauges use. Two things here are deliberate:
  #
  #   * The CPU sample is skipped when there is no baseline yet (the first tick
  #     after a start, enable or reset). Scheduler wall time is cumulative, so
  #     differencing against nothing would report since-boot utilisation as if
  #     it belonged to this minute.
  #   * The raw readings are also kept on the state, outside the window. The
  #     window answers "what did this minute look like"; the live tile needs
  #     "what is it right now", and a gauge cannot give that back.
  defp fold_instance_gauges(state) do
    {cpu, scheduler_prev} = InstanceHealth.sample_cpu(state.scheduler_prev)
    {reductions, reductions_prev} = InstanceHealth.sample_reductions(state.reductions_prev)
    load = InstanceHealth.sample_load()
    memory = InstanceHealth.sample_memory()
    counts = InstanceHealth.sample_counts()

    system =
      state.metrics.system
      |> fold_cpu(cpu)
      |> Map.update!(:reductions, &(&1 + reductions))
      |> fold_load(load)
      # Set from the BEAM, NOT from the load sample. `sample_load/0` returns nil
      # whenever os_mon cannot answer, and leaving the count alone then writes
      # the reset default of 0 — a claim that the machine has zero cores — for
      # every minute of the outage. The core count is a VM read that cannot
      # fail, so it is taken separately from the load average that needs os_mon.
      |> Map.put(:cpu_count, InstanceHealth.cpu_count())
      |> bump(:beam_memory_total, memory.total)
      |> bump(:beam_memory_processes, memory.processes)
      |> bump(:beam_memory_binary, memory.binary)
      |> bump(:beam_memory_ets, memory.ets)
      |> bump(:port_count, counts.port_count)
      |> bump(:process_count, counts.process_count)
      |> Map.put(:port_limit, counts.port_limit)
      |> Map.put(:process_limit, counts.process_limit)

    %{
      state
      | metrics: %{state.metrics | system: system},
        scheduler_prev: scheduler_prev,
        reductions_prev: reductions_prev,
        last_instance_sample: %{cpu: cpu, load: load, memory: memory, counts: counts}
    }
  end

  defp fold_cpu(system, nil), do: system

  defp fold_cpu(system, cpu) do
    system
    |> bump(:cpu_normal, cpu.normal)
    |> bump(:cpu_dirty_cpu, cpu.dirty_cpu)
    |> bump(:cpu_dirty_io, cpu.dirty_io)
  end

  defp fold_load(system, nil), do: system

  defp fold_load(system, load), do: bump(system, :load_per_core, load.load_per_core)

  # `{0, 0}` is MemoryPressure's pre-first-poll sentinel, not a reading. Folding
  # it would record "no RAM available" for every minute between boot and that
  # first poll.
  defp fold_memory(system, {0, 0}), do: system

  defp fold_memory(system, {available, total}) do
    system
    |> bump(:memory_available, available)
    |> Map.put(:memory_total_bytes, if(total > 0, do: total, else: system.memory_total_bytes))
  end

  # ------------------------------------------------------------------
  # Event routing
  #
  # Tenant-attributable events land in that tenant's window; an event whose
  # metadata has no tenant_id is DROPPED rather than spread across tenants —
  # inventing an attribution is what produced the N×-over-reporting defect.
  # Installation-global events land in the system window.
  # ------------------------------------------------------------------

  defp record_metric(metrics, event, measurements, meta) do
    case classify(event, measurements, meta) do
      {:tenant, fun} -> update_tenant(metrics, meta[:tenant_id], fun)
      {:system, fun} -> %{metrics | system: fun.(metrics.system)}
      :ignore -> metrics
    end
  end

  defp update_tenant(metrics, tenant_id, _fun) when not is_binary(tenant_id), do: metrics

  defp update_tenant(metrics, tenant_id, fun) do
    window = Map.get(metrics.tenants, tenant_id) || new_tenant_window()
    %{metrics | tenants: Map.put(metrics.tenants, tenant_id, fun.(window))}
  end

  # ---- tenant-attributable ----

  # Inbound: the CONNECT interception handshake the proxy performs WITH THE
  # CLIENT (connect.ex wraps `:ssl.handshake/3` on the client socket). The
  # event name means "handshake with the client", not "as a client".
  defp classify([:alternera_proxy, :ssl, :client_handshake], %{duration: d}, _meta),
    do: {:tenant, &prepend(&1, :ssl_handshake, d)}

  # Outbound: TLS negotiation with an upstream, TCP connect already subtracted.
  defp classify([:alternera_proxy, :ssl, :upstream_handshake], %{duration_us: d}, _meta),
    do: {:tenant, &prepend(&1, :upstream_handshake, d)}

  defp classify([:alternera_proxy, :streaming, :h1_pool, :checkout_full], _m, _meta),
    do: {:tenant, &bump(&1, :checkout_full_count)}

  defp classify([:alternera_proxy, :streaming, :h1_pool, :drain_failed], _m, _meta),
    do: {:tenant, &bump(&1, :pool_drain_failures)}

  defp classify([:alternera_proxy, :streaming, :h2_holder, :init], _m, _meta),
    do: {:tenant, &bump(&1, :h2_connections_opened)}

  defp classify([:alternera_proxy, :streaming, :h2_holder, :init_failed], _m, _meta),
    do: {:tenant, &bump(&1, :h2_connection_failures)}

  defp classify([:alternera_proxy, :streaming, :h2_holder, :terminate], _m, _meta),
    do: {:tenant, &bump(&1, :h2_connections_closed)}

  defp classify([:alternera_proxy, :streaming, :h2, :push_promise, :refused], _m, _meta),
    do: {:tenant, &bump(&1, :h2_streams_refused)}

  defp classify([:alternera_proxy, :streaming, :bridge, :decided], _m, _meta),
    do: {:tenant, &bump(&1, :h2_bridge_allowed)}

  defp classify([:alternera_proxy, :streaming, :bridge, :refused], _m, _meta),
    do: {:tenant, &bump(&1, :h2_bridge_refused)}

  defp classify([:alternera_proxy, :streaming, :send_queue, :overflow], _m, _meta),
    do: {:tenant, &bump(&1, :h2_send_queue_overflows)}

  # ---- WebSocket (group C) ----

  defp classify([:alternera_proxy, :streaming, :websocket, :upgrade, :stop], m, _meta) do
    duration = Map.get(m, :duration_us, 0)
    {:tenant, &prepend(&1, :ws_upgrade, duration)}
  end

  defp classify([:alternera_proxy, :streaming, :websocket, :upgrade, :failed], _m, _meta),
    do: {:tenant, &bump(&1, :ws_upgrade_failures)}

  defp classify([:alternera_proxy, :streaming, :websocket, :session, :start], _m, _meta),
    do: {:tenant, &bump(&1, :ws_sessions_opened)}

  # Byte totals come off the relay summary, which counts EVERY relayed byte —
  # including frames the recorder never parsed. That makes it authoritative
  # over the per-message counters below.
  defp classify([:alternera_proxy, :streaming, :websocket, :session, :stop], m, _meta) do
    c2u = Map.get(m, :bytes_c2u, 0)
    u2c = Map.get(m, :bytes_u2c, 0)

    {:tenant,
     fn w ->
       w
       |> Map.update!(:ws_sessions_closed, &(&1 + 1))
       |> Map.update!(:ws_bytes_c2u, &(&1 + c2u))
       |> Map.update!(:ws_bytes_u2c, &(&1 + u2c))
     end}
  end

  # ---- reverse proxy: attributable once SNI resolved a site ----

  # A completed reverse handshake always matched a site, so `tenant_id` is
  # structurally present (listener.ex passes `entry.tenant_id`). Counting it
  # per tenant is what makes per-site TLS cost readable; the installation-wide
  # view re-derives it by summing tenant rows.
  defp classify([:alternera_proxy, :reverse_proxy, :handshake], %{duration: d}, _meta) do
    {:tenant,
     fn w ->
       w
       |> Map.update!(:reverse_handshakes, &(&1 + 1))
       |> Map.update!(:reverse_handshake, &[d | &1])
     end}
  end

  # ---- reverse proxy refusals: tenant when the site resolved, else global ----

  defp classify([:alternera_proxy, :reverse_proxy, :refused], _m, meta) do
    if is_binary(meta[:tenant_id]) do
      {:tenant, &bump(&1, :front_door_refusals)}
    else
      {:system, &bump(&1, :reverse_unattributed_refusals)}
    end
  end

  # ---- installation-global ----

  defp classify([:alternera_proxy, :reverse_proxy, :accept], _m, _meta),
    do: {:system, &bump(&1, :reverse_accepts)}

  defp classify([:alternera_proxy, :reverse_proxy, :handshake_refused], _m, _meta),
    do: {:system, &bump(&1, :reverse_handshake_refusals)}

  defp classify([:alternera_proxy, :secure_ingress, :handshake], %{duration: d}, _meta) do
    {:system,
     fn s ->
       s
       |> Map.update!(:secure_handshakes, &(&1 + 1))
       |> Map.update!(:secure_handshake, &[d | &1])
     end}
  end

  defp classify([:alternera_proxy, :secure_ingress, :refused], _m, _meta),
    do: {:system, &bump(&1, :secure_refusals)}

  defp classify([:alternera_proxy, :secure_ingress, :preamble], _m, meta) do
    key = if meta[:result] == :ok, do: :preamble_ok, else: :preamble_refused
    {:system, &bump(&1, key)}
  end

  defp classify([:alternera_proxy, :secure_ingress, :client_cert_refused], _m, _meta),
    do: {:system, &bump(&1, :client_cert_refusals)}

  defp classify([:alternera_proxy, :secure_ingress, :plaintext_refused], _m, _meta),
    do: {:system, &bump(&1, :plaintext_refusals)}

  defp classify([:alternera_proxy, :connection_admission, :rejected], _m, _meta),
    do: {:system, &bump(&1, :admission_rejected)}

  defp classify([:alternera_proxy, :accept_worker, :rejected], _m, _meta),
    do: {:system, &bump(&1, :accept_worker_rejected)}

  # Admission's other two counters are installation caps that fire before any
  # tenant is known. This one is the tenant's OWN quota, so it belongs to them.
  defp classify([:alternera_proxy, :connection_admission, :tenant_quota_exceeded], _m, _meta),
    do: {:tenant, &bump(&1, :tenant_quota_rejections)}

  defp classify([:alternera_proxy, :recording_buffer, :depth], measurements, meta) do
    case Map.get(@buffer_prefixes, meta[:buffer]) do
      nil ->
        :ignore

      prefix ->
        depth = Map.get(measurements, :depth, 0)

        {:system,
         fn s ->
           Map.update!(s, :depth, &Map.update!(&1, prefix, fn g -> bump_gauge(g, depth) end))
         end}
    end
  end

  defp classify([:alternera_proxy, buffer, :error], _m, _meta)
       when buffer in [
              :exchange_buffer,
              :websocket_message_buffer,
              :websocket_session_buffer,
              :pipeline_execution_buffer
            ],
       do: {:system, &bump(&1, :recording_errors)}

  # A subscribed event with no clause above would silently vanish; the
  # subscribed-events guard test makes that impossible to reach unnoticed.
  defp classify(_event, _measurements, _meta), do: :ignore

  defp queue_timeout?(%{result: {:error, %DBConnection.ConnectionError{reason: :queue_timeout}}}),
    do: true

  defp queue_timeout?(_meta), do: false

  defp bump(window, key), do: Map.update!(window, key, &(&1 + 1))
  defp prepend(window, key, value), do: Map.update!(window, key, &[value | &1])

  defp status_class_key(:s1xx), do: :responses_1xx
  defp status_class_key(:s2xx), do: :responses_2xx
  defp status_class_key(:s3xx), do: :responses_3xx
  defp status_class_key(:s4xx), do: :responses_4xx
  defp status_class_key(:s5xx), do: :responses_5xx
  defp status_class_key(_), do: nil

  # The tenant window's histogram series (`MetricsAccumulator.histogram/4`):
  # every series the accumulator feeds. The rare ones, which come in as a
  # `{:telemetry_event, ...}` message (`handle_telemetry_event/4`), are
  # sample lists.
  @histogram_fields [
    :latency,
    :checkout,
    :h2_acquire,
    :overhead_auth,
    :overhead_routing,
    :overhead_test_matching,
    :pipeline_match,
    :pipeline_request,
    :pipeline_response,
    :pipeline_outbound,
    :pipeline_reductions
  ]

  # Installation-wide view of every tenant window: used by the global
  # aggregate and the console report. Counters sum, sample lists concatenate,
  # histograms add bucket by bucket.
  defp merge_tenant_windows([]), do: new_tenant_window()

  defp merge_tenant_windows(windows) do
    Enum.reduce(windows, new_tenant_window(), fn window, acc ->
      Map.new(acc, fn
        {:rps_buckets, buckets} ->
          {:rps_buckets, Map.merge(buckets, window.rps_buckets, fn _k, a, b -> a + b end)}

        {key, value} when is_list(value) ->
          {key, value ++ Map.fetch!(window, key)}

        {key, histogram} when key in @histogram_fields ->
          {key, add_histograms(histogram, Map.fetch!(window, key))}

        # Gauges are maps, so the numeric clause below would raise on them.
        # Merging keeps the gauge shape (min/max/sum/count) so the result is
        # still foldable: min ignores unsampled tenants, count/sum add up so
        # the average stays a per-sample average across the installation.
        {key, %{count: _} = gauge} ->
          {key, merge_gauge(gauge, Map.fetch!(window, key))}

        {key, value} ->
          {key, value + Map.fetch!(window, key)}
      end)
    end)
  end

  defp merge_gauge(a, b) do
    %{
      min: min_ignoring_nil(a.min, b.min),
      max: max(a.max, b.max),
      sum: a.sum + b.sum,
      count: a.count + b.count
    }
  end

  defp min_ignoring_nil(nil, b), do: b
  defp min_ignoring_nil(a, nil), do: a
  defp min_ignoring_nil(a, b), do: min(a, b)

  # ------------------------------------------------------------------
  # Flush (data-model.md §1, §2)
  # ------------------------------------------------------------------

  # Returns {tenant_rows_written, broadcast_payloads, updated_active_tenants,
  # reclaim_counter_value}. The last element is the since-boot reclaim total as
  # of this flush; the caller stores it so the next flush can report a delta.
  #
  # `hold_metrics` is NOT checked here: its contract is "flushes still save to
  # the DB, they just don't reset the in-memory window", so the decision to
  # reset belongs to the caller.
  defp do_flush(%__MODULE__{start_time: nil} = state),
    do: {0, [], state.active_tenants, state.last_reclaimed}

  defp do_flush(%__MODULE__{} = state) do
    elapsed_ms = System.monotonic_time(:millisecond) - state.start_time
    interval_seconds = div(elapsed_ms, 1000)

    # Skip sub-second intervals. Production flushes every 60s so this never
    # bites there; it stops a burst of reset/flush calls writing degenerate rows.
    if interval_seconds < 1 do
      {0, [], state.active_tenants, state.last_reclaimed}
    else
      # `snapshot_at` is the START of the interval. Deriving it by subtracting
      # the measured elapsed time (rather than stamping "now") is what makes
      # the timeline bucket a minute's traffic into that minute instead of the
      # next one.
      snapshot_at = DateTime.add(DateTime.utc_now(), -elapsed_ms, :millisecond)

      tenants_with_data =
        state.metrics.tenants
        |> Enum.reject(fn {_id, window} -> empty_window?(window) end)
        |> Map.new()

      {count, snapshots} =
        write_tenant_snapshots(tenants_with_data, snapshot_at, interval_seconds)

      write_pipeline_snapshots(state.metrics.pipelines, snapshot_at, interval_seconds)

      # The reclaim counter is cumulative since boot (the monitor card's
      # "has anything ever leaked" signal). History wants the rate, so store
      # what this interval alone reclaimed.
      reclaimed_now = StreamBudget.total_reclaimed()
      reclaimed_delta = max(reclaimed_now - state.last_reclaimed, 0)

      # Read fresh rather than trusting the cached value: the cache exists for
      # the live tile, and a node that booted before its memory reader had
      # polled would otherwise write "ceiling unknown" for every minute of its
      # life.
      write_system_snapshot(
        state.metrics.system,
        snapshot_at,
        interval_seconds,
        reclaimed_delta,
        InstanceHealth.memory_ceiling(),
        window_requests(state.metrics.tenants)
      )

      updated_active_tenants =
        MapSet.union(state.active_tenants, MapSet.new(Map.keys(tenants_with_data)))

      # Idle-but-known tenants get a zero broadcast (never a DB row) so an
      # open Metrics tab shows the drop to zero instead of freezing on the
      # last non-zero value.
      zero_snapshots =
        state.active_tenants
        |> MapSet.difference(MapSet.new(Map.keys(tenants_with_data)))
        |> Enum.map(&zero_broadcast_payload(&1, snapshot_at))

      {count, snapshots ++ zero_snapshots, updated_active_tenants, reclaimed_now}
    end
  end

  # Requests every tenant's window counted on this node, the divisor of the
  # node's reductions per request.
  defp window_requests(tenants) do
    Enum.reduce(tenants, 0, fn {_tenant_id, window}, acc -> acc + window.total_requests end)
  end

  defp write_tenant_snapshots(tenants, snapshot_at, interval_seconds) do
    Enum.reduce(tenants, {0, []}, fn {tenant_id, window}, {count, payloads} ->
      attrs = tenant_snapshot_attrs(window, snapshot_at, interval_seconds)

      case PerformanceMetricSnapshot.create(attrs,
             actor: AlterneraProxy.SystemActor.new(),
             tenant: tenant_id
           ) do
        {:ok, snapshot} ->
          {count + 1, [broadcast_payload(snapshot, tenant_id, interval_seconds) | payloads]}

        {:error, error} ->
          Logger.error(
            "Failed to create performance metric snapshot for tenant #{tenant_id}: #{inspect(error)}"
          )

          {count, payloads}
      end
    end)
  end

  # One row per pipeline that applied, or had an execution written, in the
  # interval, with the pipeline's name as it is now (one read per tenant),
  # so the row still reads by name once the pipeline is gone. A failed
  # write is logged and costs that row alone.
  defp write_pipeline_snapshots(pipelines, snapshot_at, interval_seconds) do
    names =
      pipelines
      |> Map.keys()
      |> Enum.group_by(fn {tenant_id, _id} -> tenant_id end, fn {_tenant, id} -> id end)
      |> Map.new(fn {tenant_id, ids} ->
        {tenant_id, PipelineHook.pipeline_names(tenant_id, ids)}
      end)

    Enum.each(pipelines, fn {{tenant_id, pipeline_id}, window} ->
      attrs =
        window
        |> pipeline_snapshot_attrs()
        |> Map.merge(%{
          pipeline_id: pipeline_id,
          pipeline_name: get_in(names, [tenant_id, pipeline_id]),
          node: to_string(Node.self()),
          snapshot_at: snapshot_at,
          interval_seconds: interval_seconds
        })

      case PipelineMetricSnapshot.create(attrs,
             actor: AlterneraProxy.SystemActor.new(),
             tenant: tenant_id
           ) do
        {:ok, _snapshot} ->
          :ok

        {:error, error} ->
          Logger.error(
            "Failed to create pipeline metric snapshot for pipeline #{pipeline_id} " <>
              "of tenant #{tenant_id}: #{inspect(error)}"
          )
      end
    end)
  end

  defp pipeline_snapshot_attrs(window) do
    request = MetricsAccumulator.histogram_stats(window.request)
    response = MetricsAccumulator.histogram_stats(window.response)
    reductions = MetricsAccumulator.histogram_stats(window.reductions)

    %{
      matched: window.matched,
      failed: window.failed,
      executions_written: window.executions_written,
      request_avg: request.avg,
      request_p95: request.p95,
      response_avg: response.avg,
      response_p95: response.p95,
      reductions_avg: reductions.avg,
      reductions_p95: reductions.p95,
      outside: window.outside,
      step_timeouts: step_timeout_rows(window.step_timeouts),
      async_started: window.async_started,
      async_refused: window.async_refused,
      async_skipped: window.async_skipped,
      async_failed: window.async_failed
    }
  end

  # The window's step timeouts as the snapshot stores them: one row per
  # step, plugin, phase and how it was stopped, with string keys, as a row
  # read back from the database has them.
  defp step_timeout_rows(step_timeouts) do
    step_timeouts
    |> Enum.map(fn {{step_id, plugin, phase, stopped_by}, count} ->
      %{
        "step_id" => step_id,
        "plugin" => plugin,
        "phase" => phase && to_string(phase),
        "stopped_by" => to_string(stopped_by),
        "count" => count
      }
    end)
    |> Enum.sort_by(&{&1["step_id"], &1["phase"], &1["stopped_by"]})
  end

  defp tenant_snapshot_attrs(window, snapshot_at, interval_seconds) do
    latency = calculate_stats(window.latency)
    checkout = calculate_stats(window.checkout)
    h2_acquire = calculate_stats(window.h2_acquire)
    ssl = calculate_stats(window.ssl_handshake)
    auth = calculate_stats(window.overhead_auth)
    routing = calculate_stats(window.overhead_routing)
    matching = calculate_stats(window.overhead_test_matching)
    ws_upgrade = calculate_stats(window.ws_upgrade)
    reverse = calculate_stats(window.reverse_handshake)
    upstream = calculate_stats(window.upstream_handshake)
    pipeline_match = MetricsAccumulator.histogram_stats(window.pipeline_match)
    pipeline_request = MetricsAccumulator.histogram_stats(window.pipeline_request)
    pipeline_response = MetricsAccumulator.histogram_stats(window.pipeline_response)
    pipeline_outbound = MetricsAccumulator.histogram_stats(window.pipeline_outbound)
    pipeline_reductions = MetricsAccumulator.histogram_stats(window.pipeline_reductions)
    pool_hosts = fold_gauge(window.pool_hosts)
    http1_live = fold_gauge(window.pool_http1_live)
    http1_registered = fold_gauge(window.pool_http1_registered)
    http2_live = fold_gauge(window.pool_http2_live)
    http2_registered = fold_gauge(window.pool_http2_registered)
    budget_active = fold_gauge(window.stream_budget_active)

    %{
      # Which node wrote this row. Every node flushes its own row per tenant
      # per minute; without this they were indistinguishable.
      node: to_string(Node.self()),
      snapshot_at: snapshot_at,
      interval_seconds: interval_seconds,
      total_requests: window.total_requests,
      http1_requests: window.http1_requests,
      http2_requests: window.http2_requests,
      max_requests_per_second: max_rps(window.rps_buckets),
      responses_1xx: window.responses_1xx,
      responses_2xx: window.responses_2xx,
      responses_3xx: window.responses_3xx,
      responses_4xx: window.responses_4xx,
      responses_5xx: window.responses_5xx,
      latency_avg: latency.avg,
      latency_p50: latency.p50,
      latency_p95: latency.p95,
      latency_p99: latency.p99,
      latency_max: latency.max,
      latency_samples: latency.count,
      checkout_avg: checkout.avg,
      checkout_p50: checkout.p50,
      checkout_p95: checkout.p95,
      checkout_max: checkout.max,
      checkout_samples: checkout.count,
      checkout_full_count: window.checkout_full_count,
      pool_drain_failures: window.pool_drain_failures,
      h2_acquire_avg: h2_acquire.avg,
      h2_acquire_p95: h2_acquire.p95,
      h2_acquire_max: h2_acquire.max,
      h2_acquire_samples: h2_acquire.count,
      ssl_handshake_avg: ssl.avg,
      ssl_handshake_p95: ssl.p95,
      ssl_handshake_max: ssl.max,
      ssl_handshake_samples: ssl.count,
      overhead_auth_avg: auth.avg,
      overhead_auth_p95: auth.p95,
      overhead_routing_avg: routing.avg,
      overhead_routing_p95: routing.p95,
      overhead_test_matching_avg: matching.avg,
      overhead_test_matching_p95: matching.p95,
      h2_connections_opened: window.h2_connections_opened,
      h2_connections_closed: window.h2_connections_closed,
      h2_connection_failures: window.h2_connection_failures,
      h2_streams_opened: window.h2_streams_opened,
      h2_streams_refused: window.h2_streams_refused,
      h2_bridge_allowed: window.h2_bridge_allowed,
      h2_bridge_refused: window.h2_bridge_refused,
      h2_send_queue_overflows: window.h2_send_queue_overflows,
      ws_sessions_opened: window.ws_sessions_opened,
      ws_sessions_closed: window.ws_sessions_closed,
      ws_upgrade_failures: window.ws_upgrade_failures,
      ws_upgrade_avg: ws_upgrade.avg,
      ws_upgrade_p95: ws_upgrade.p95,
      ws_upgrade_samples: ws_upgrade.count,
      ws_messages_c2u: window.ws_messages_c2u,
      ws_messages_u2c: window.ws_messages_u2c,
      ws_bytes_c2u: window.ws_bytes_c2u,
      ws_bytes_u2c: window.ws_bytes_u2c,
      front_door_refusals: window.front_door_refusals,
      reverse_handshakes: reverse.count,
      reverse_handshake_avg: reverse.avg,
      reverse_handshake_p95: reverse.p95,
      tenant_quota_rejections: window.tenant_quota_rejections,
      upstream_handshake_avg: upstream.avg,
      upstream_handshake_p95: upstream.p95,
      upstream_handshake_samples: upstream.count,
      pipeline_exchanges: window.pipeline_exchanges,
      pipeline_match_avg: pipeline_match.avg,
      pipeline_match_p95: pipeline_match.p95,
      pipeline_request_avg: pipeline_request.avg,
      pipeline_request_p95: pipeline_request.p95,
      pipeline_response_avg: pipeline_response.avg,
      pipeline_response_p95: pipeline_response.p95,
      pipeline_outbound_avg: pipeline_outbound.avg,
      pipeline_outbound_p95: pipeline_outbound.p95,
      pipeline_reductions_avg: pipeline_reductions.avg,
      pipeline_reductions_p95: pipeline_reductions.p95,
      pipeline_outside: window.pipeline_outside,
      pipeline_executions_written: window.pipeline_executions_written,
      pool_hosts_max: pool_hosts.max,
      pool_http1_live_avg: http1_live.avg,
      pool_http1_live_max: http1_live.max,
      pool_http1_registered_max: http1_registered.max,
      pool_http2_live_avg: http2_live.avg,
      pool_http2_live_max: http2_live.max,
      pool_http2_registered_max: http2_registered.max,
      stream_budget_active_avg: budget_active.avg,
      stream_budget_active_max: budget_active.max,
      stream_budget_min: gauge_min_or_nil(window.stream_budget_budget),
      stream_budget_initial: StreamBudget.initial_budget()
    }
  end

  # ALWAYS written, even on an idle node: the gauges (recording depth) and the
  # front-door counters always have a meaningful value, and a missing row is
  # indistinguishable from a stopped node in the timeline.
  defp write_system_snapshot(
         system,
         snapshot_at,
         interval_seconds,
         reclaimed_delta,
         memory_ceiling,
         requests
       ) do
    secure = calculate_stats(system.secure_handshake)
    db_queue = calculate_stats(system.db_queue)
    db_traffic_queue = calculate_stats(system.db_traffic_queue)
    pool_queue = fold_gauge(system.db_traffic_pool_queue)
    main_pool_queue = fold_gauge(system.db_main_pool_queue)
    inbound = fold_gauge(system.inbound_queue)
    outbound_http1 = fold_gauge(system.outbound_http1_queue)
    outbound_http2 = fold_gauge(system.outbound_http2_streams)
    h2_window = fold_gauge(system.h2_window_bytes)
    memory = fold_gauge(system.memory_available)
    held = fold_gauge(system.held_memory_held)
    held_waiting = fold_gauge(system.held_memory_waiting)
    held_line = HeldBytesBudget.take_interval()

    attrs =
      %{
        node: to_string(Node.self()),
        snapshot_at: snapshot_at,
        interval_seconds: interval_seconds,
        secure_handshakes: system.secure_handshakes,
        secure_handshake_avg: secure.avg,
        secure_handshake_p95: secure.p95,
        secure_refusals: system.secure_refusals,
        preamble_ok: system.preamble_ok,
        preamble_refused: system.preamble_refused,
        client_cert_refusals: system.client_cert_refusals,
        plaintext_refusals: system.plaintext_refusals,
        reverse_accepts: system.reverse_accepts,
        reverse_handshake_refusals: system.reverse_handshake_refusals,
        reverse_unattributed_refusals: system.reverse_unattributed_refusals,
        admission_rejected: system.admission_rejected,
        accept_worker_rejected: system.accept_worker_rejected,
        db_queue_avg: db_queue.avg,
        db_queue_p95: db_queue.p95,
        db_queue_max: db_queue.max,
        db_queue_samples: db_queue.count,
        db_traffic_queue_avg: db_traffic_queue.avg,
        db_traffic_queue_p95: db_traffic_queue.p95,
        db_traffic_queue_max: db_traffic_queue.max,
        db_traffic_queue_samples: db_traffic_queue.count,
        db_main_queue_timeouts: system.db_main_queue_timeouts,
        db_traffic_queue_timeouts: system.db_traffic_queue_timeouts,
        db_traffic_pool_queue_avg: pool_queue.avg,
        db_traffic_pool_queue_max: pool_queue.max,
        db_main_pool_queue_avg: main_pool_queue.avg,
        db_main_pool_queue_max: main_pool_queue.max,
        inbound_queue_avg: inbound.avg,
        inbound_queue_max: inbound.max,
        outbound_http1_queue_avg: outbound_http1.avg,
        outbound_http1_queue_max: outbound_http1.max,
        outbound_http2_streams_avg: outbound_http2.avg,
        outbound_http2_streams_max: outbound_http2.max,
        h2_window_bytes_min: gauge_min_or_nil(system.h2_window_bytes),
        h2_window_bytes_max: h2_window.max,
        memory_available_min: gauge_min_or_nil(system.memory_available),
        memory_available_avg: memory.avg,
        memory_total_bytes: system.memory_total_bytes,
        stream_budget_reclaimed: reclaimed_delta,
        # nil when the budget is off or the minute held no sample: 0 would
        # claim nothing was held, or that the limit was 0.
        held_memory_held_max: if(system.held_memory_held.count > 0, do: held.max),
        held_memory_held_avg: if(system.held_memory_held.count > 0, do: held.avg),
        held_memory_limit_min: gauge_min_or_nil(system.held_memory_limit),
        held_memory_waiting_max: held_waiting.max,
        held_memory_waited: held_line.waited,
        held_memory_wait_ms: held_line.wait_ms_total,
        held_memory_wait_ms_max: held_line.wait_ms_max,
        held_memory_timed_out: held_line.timed_out,
        held_memory_line_full: held_line.line_full,
        held_memory_refused: held_line.refused,
        recording_errors: system.recording_errors
      }
      |> Map.merge(depth_attrs(system.depth))
      |> Map.merge(instance_health_attrs(system, memory_ceiling))
      # Counts rather than a rate or a ratio, so the timeline can divide sums
      # across nodes: reductions per request is all nodes' reductions over all
      # nodes' requests, never an average of each node's ratio.
      |> Map.merge(%{reductions: system.reductions, requests: requests})

    case SystemMetricSnapshot.create(attrs, actor: AlterneraProxy.SystemActor.new()) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error("Failed to create system metric snapshot: #{inspect(error)}")
        :error
    end
  end

  # Instance health (036). The CPU and load columns go in as nil when the
  # interval held no sample — a minute with fewer than two ticks has no delta
  # to report, and a defaulted 0 there would draw an idle node. The counts are
  # read every tick regardless, so their zeros are real.
  defp instance_health_attrs(system, memory_ceiling) do
    beam_total = fold_gauge(system.beam_memory_total)
    ports = fold_gauge(system.port_count)
    processes = fold_gauge(system.process_count)

    {ceiling_bytes, ceiling_source} =
      case memory_ceiling do
        {bytes, source} -> {bytes, to_string(source)}
        _ -> {nil, nil}
      end

    %{
      cpu_normal_avg: gauge_avg_or_nil(system.cpu_normal),
      cpu_normal_max: gauge_max_or_nil(system.cpu_normal),
      cpu_dirty_cpu_avg: gauge_avg_or_nil(system.cpu_dirty_cpu),
      cpu_dirty_cpu_max: gauge_max_or_nil(system.cpu_dirty_cpu),
      cpu_dirty_io_avg: gauge_avg_or_nil(system.cpu_dirty_io),
      cpu_dirty_io_max: gauge_max_or_nil(system.cpu_dirty_io),
      load_per_core_avg: gauge_avg_or_nil(system.load_per_core),
      load_per_core_max: gauge_max_or_nil(system.load_per_core),
      cpu_count: system.cpu_count,
      beam_memory_total_avg: beam_total.avg,
      beam_memory_total_max: beam_total.max,
      beam_memory_processes_max: fold_gauge(system.beam_memory_processes).max,
      beam_memory_binary_max: fold_gauge(system.beam_memory_binary).max,
      beam_memory_ets_max: fold_gauge(system.beam_memory_ets).max,
      memory_ceiling_bytes: ceiling_bytes,
      memory_ceiling_source: ceiling_source,
      port_count_avg: ports.avg,
      port_count_max: ports.max,
      port_limit: system.port_limit,
      socket_ports_max: fold_gauge(system.socket_ports).max,
      process_count_avg: processes.avg,
      process_count_max: processes.max,
      process_limit: system.process_limit
    }
  end

  defp depth_attrs(depth) do
    Enum.reduce(depth, %{}, fn {prefix, gauge}, acc ->
      folded = fold_gauge(gauge)

      acc
      |> Map.put(:"#{prefix}_depth_min", folded.min)
      |> Map.put(:"#{prefix}_depth_avg", folded.avg)
      |> Map.put(:"#{prefix}_depth_max", folded.max)
    end)
  end

  # A window is empty when nothing at all landed in it. Checked structurally
  # rather than off `total_requests` alone: a minute of pure WebSocket relay
  # or pure front-door refusals has no `total_request` events but is very much
  # not "no data" (the old code keyed the whole flush off total_request and so
  # never snapshotted such a tenant).
  defp empty_window?(window) do
    Enum.all?(window, fn
      {:rps_buckets, buckets} -> buckets == %{}
      {_key, value} when is_list(value) -> value == []
      # A gauge is a map, so without this clause it would never compare equal
      # to 0 and EVERY tenant window would read as non-empty — a row per
      # tenant per minute, forever. An unsampled gauge is empty; a sampled one
      # is real activity even with no requests (a live-but-idle pool is
      # exactly the occupancy history this table exists to keep).
      {_key, %{count: count}} -> count == 0
      {_key, value} -> value == 0
    end)
  end

  defp max_rps(buckets) when map_size(buckets) == 0, do: 0
  defp max_rps(buckets), do: buckets |> Map.values() |> Enum.max()

  defp calculate_stats([]), do: %{count: 0, avg: 0.0, p50: 0.0, p95: 0.0, p99: 0.0, max: 0.0}

  # A histogram series (`MetricsAccumulator.histogram/4`): the same summary,
  # its percentiles each the mean of the bucket it falls in.
  defp calculate_stats(histogram) when is_map(histogram),
    do: MetricsAccumulator.histogram_stats(histogram)

  # Nearest-rank percentiles over the retained samples. Adequate at
  # minute-scale sample counts and already battle-tested here.
  defp calculate_stats(samples) do
    sorted = Enum.sort(samples)
    count = length(sorted)
    max = List.last(sorted)

    %{
      count: count,
      avg: Enum.sum(sorted) / count / 1.0,
      p50: nearest_rank(sorted, count, 0.50, max),
      p95: nearest_rank(sorted, count, 0.95, max),
      p99: nearest_rank(sorted, count, 0.99, max),
      max: max / 1.0
    }
  end

  defp nearest_rank(sorted, count, quantile, fallback) do
    index = max(round(count * quantile) - 1, 0)
    (Enum.at(sorted, index) || fallback) / 1.0
  end

  # ------------------------------------------------------------------
  # Range aggregation (data-model.md §4)
  #
  # Counts sum. Averages and percentiles are SAMPLE-WEIGHTED — a minute with
  # 3 requests must not pull the headline as hard as a minute with 3000. Each
  # percentile additionally gets a `*_worst` key carrying the worst single
  # minute, because a weighted average of per-minute p95s is not the range's
  # p95 and the incident signal would otherwise be lost. The old code reported
  # max-of-p95 AS "p95", with no way to tell which you were looking at.
  # ------------------------------------------------------------------

  # {aggregate_key, snapshot avg field, snapshot samples field,
  #  [percentile fields]} — drives both the sum/weight pass and the empty map.
  @latency_groups [
    {:latency, :latency_avg, :latency_samples, [:latency_p50, :latency_p95, :latency_p99],
     :latency_max},
    {:checkout, :checkout_avg, :checkout_samples, [:checkout_p50, :checkout_p95], :checkout_max},
    {:h2_acquire, :h2_acquire_avg, :h2_acquire_samples, [:h2_acquire_p95], :h2_acquire_max},
    {:ssl_handshake, :ssl_handshake_avg, :ssl_handshake_samples, [:ssl_handshake_p95],
     :ssl_handshake_max},
    {:ws_upgrade, :ws_upgrade_avg, :ws_upgrade_samples, [:ws_upgrade_p95], nil},
    # Reverse-proxy TLS. The count field IS the sample count, so it is a
    # latency group rather than a plain counter.
    {:reverse_handshake, :reverse_handshake_avg, :reverse_handshakes, [:reverse_handshake_p95],
     nil},
    # Outbound TLS to upstreams. Its inbound twin is `ssl_handshake`.
    {:upstream_handshake, :upstream_handshake_avg, :upstream_handshake_samples,
     [:upstream_handshake_p95], nil},
    # What the pipelines cost an exchange they applied to, and the part of
    # it spent waiting on outbound calls. The four share one weight, the
    # exact count of such exchanges.
    {:pipeline_match, :pipeline_match_avg, :pipeline_exchanges, [:pipeline_match_p95], nil},
    {:pipeline_request, :pipeline_request_avg, :pipeline_exchanges, [:pipeline_request_p95], nil},
    {:pipeline_response, :pipeline_response_avg, :pipeline_exchanges, [:pipeline_response_p95],
     nil},
    {:pipeline_outbound, :pipeline_outbound_avg, :pipeline_exchanges, [:pipeline_outbound_p95],
     nil},
    # The steps' reductions per exchange, on the same weight: a count of
    # work, not a time.
    {:pipeline_reductions, :pipeline_reductions_avg, :pipeline_exchanges,
     [:pipeline_reductions_p95], nil}
  ]

  @counter_fields [
    :total_requests,
    :http1_requests,
    :http2_requests,
    :responses_1xx,
    :responses_2xx,
    :responses_3xx,
    :responses_4xx,
    :responses_5xx,
    :checkout_full_count,
    :pool_drain_failures,
    :h2_connections_opened,
    :h2_connections_closed,
    :h2_connection_failures,
    :h2_streams_opened,
    :h2_streams_refused,
    :h2_bridge_allowed,
    :h2_bridge_refused,
    :h2_send_queue_overflows,
    :ws_sessions_opened,
    :ws_sessions_closed,
    :ws_upgrade_failures,
    :ws_messages_c2u,
    :ws_messages_u2c,
    :ws_bytes_c2u,
    :ws_bytes_u2c,
    :front_door_refusals,
    :tenant_quota_rejections,
    :pipeline_executions_written,
    :pipeline_outside
  ]

  # Stage overheads carry no sample count of their own, so they weight by the
  # tenant's request count for that minute.
  @overhead_fields [
    :overhead_auth_avg,
    :overhead_auth_p95,
    :overhead_routing_avg,
    :overhead_routing_p95,
    :overhead_test_matching_avg,
    :overhead_test_matching_p95
  ]

  @doc false
  def empty_aggregated_metrics do
    counters = Map.new(@counter_fields, &{&1, 0})
    overheads = Map.new(@overhead_fields, &{&1, 0.0})

    latency =
      Enum.reduce(@latency_groups, %{}, fn {group, _avg, samples, pcts, max_field}, acc ->
        acc
        |> Map.put(:"#{group}_avg", 0.0)
        |> Map.put(samples, 0)
        |> then(fn m -> if max_field, do: Map.put(m, max_field, 0.0), else: m end)
        |> then(fn m ->
          Enum.reduce(pcts, m, fn pct, inner ->
            inner |> Map.put(pct, 0.0) |> Map.put(:"#{pct}_worst", 0.0)
          end)
        end)
      end)

    counters
    |> Map.merge(overheads)
    |> Map.merge(latency)
    |> Map.merge(%{
      max_requests_per_second: 0,
      requests_per_second: 0.0,
      interval_seconds: 0,
      snapshot_count: 0,
      from_time: nil,
      to_time: nil
    })
  end

  @doc """
  Folds the rows several nodes wrote for one tenant-minute into one row of the
  same shape, for a timeline bucket.

  It is the range aggregate applied to a single minute, so a minute and a range
  combine the same way: counters are summed, each average is weighted by its
  own sample count (the stage overheads by `total_requests`), and each max is
  the max. Each percentile is the WORST node's, not the weighted mean the range
  aggregate reports: a percentile of the merged population cannot be rebuilt
  from per-node percentiles, and a mean of them would hide the one node that
  was slow — which, inside a single minute, is the story.

  Rates are left out. A row's rate is its count over its own interval, the
  nodes' intervals differ (a node that started mid-minute flushed a short
  one), and the aggregate's summed `interval_seconds` is a range's length, not
  a minute's. The caller sums per-row rates instead.
  """
  def merge_node_rows([_ | _] = rows) do
    aggregate = aggregate_db_snapshots(rows)

    worst =
      for {_group, _avg, _samples, pcts, _max} <- @latency_groups,
          pct <- pcts,
          into: %{},
          do: {pct, Map.fetch!(aggregate, :"#{pct}_worst")}

    aggregate
    |> Map.merge(worst)
    |> Map.drop([
      :requests_per_second,
      :max_requests_per_second,
      :interval_seconds,
      :snapshot_count,
      :from_time,
      :to_time
    ])
  end

  defp aggregate_db_snapshots([]), do: empty_aggregated_metrics()

  defp aggregate_db_snapshots(snapshots) do
    counters = Map.new(@counter_fields, &{&1, sum_field(snapshots, &1)})
    total_seconds = sum_field(snapshots, :interval_seconds)
    total_requests = counters.total_requests

    latency =
      Enum.reduce(@latency_groups, %{}, fn {group, avg_field, samples_field, pcts, max_field},
                                           acc ->
        samples = sum_field(snapshots, samples_field)

        acc
        |> Map.put(:"#{group}_avg", weighted_avg(snapshots, avg_field, samples_field))
        |> Map.put(samples_field, samples)
        |> then(fn m ->
          if max_field, do: Map.put(m, max_field, max_field(snapshots, max_field)), else: m
        end)
        |> then(fn m ->
          Enum.reduce(pcts, m, fn pct, inner ->
            inner
            |> Map.put(pct, weighted_avg(snapshots, pct, samples_field))
            |> Map.put(:"#{pct}_worst", max_field(snapshots, pct))
          end)
        end)
      end)

    overheads =
      Map.new(@overhead_fields, &{&1, weighted_avg(snapshots, &1, :total_requests)})

    counters
    |> Map.merge(overheads)
    |> Map.merge(latency)
    |> Map.merge(%{
      max_requests_per_second: max_field(snapshots, :max_requests_per_second) |> trunc(),
      requests_per_second: if(total_seconds > 0, do: total_requests / total_seconds, else: 0.0),
      interval_seconds: total_seconds,
      snapshot_count: length(snapshots),
      from_time: nil,
      to_time: nil
    })
  end

  # Folds the live (not yet flushed) window into a range aggregate so the tab
  # and the chart agree on the current minute instead of the tab running a
  # minute ahead of the chart.
  defp merge_current_window(aggregate, nil), do: aggregate

  defp merge_current_window(aggregate, window) do
    if empty_window?(window) do
      aggregate
    else
      current = aggregate_db_snapshots([tenant_snapshot_attrs(window, nil, 60)])
      merge_aggregates(aggregate, current)
    end
  end

  defp merge_aggregates(a, b) do
    counters = Map.new(@counter_fields, &{&1, Map.fetch!(a, &1) + Map.fetch!(b, &1)})

    latency =
      Enum.reduce(@latency_groups, %{}, fn {group, _avg, samples_field, pcts, max_field}, acc ->
        wa = Map.fetch!(a, samples_field)
        wb = Map.fetch!(b, samples_field)
        avg_key = :"#{group}_avg"

        acc
        |> Map.put(avg_key, weight_two(Map.fetch!(a, avg_key), wa, Map.fetch!(b, avg_key), wb))
        |> Map.put(samples_field, wa + wb)
        |> then(fn m ->
          if max_field,
            do: Map.put(m, max_field, max(Map.fetch!(a, max_field), Map.fetch!(b, max_field))),
            else: m
        end)
        |> then(fn m ->
          Enum.reduce(pcts, m, fn pct, inner ->
            worst = :"#{pct}_worst"

            inner
            |> Map.put(pct, weight_two(Map.fetch!(a, pct), wa, Map.fetch!(b, pct), wb))
            |> Map.put(worst, max(Map.fetch!(a, worst), Map.fetch!(b, worst)))
          end)
        end)
      end)

    overheads =
      Map.new(@overhead_fields, fn field ->
        {field,
         weight_two(
           Map.fetch!(a, field),
           a.total_requests,
           Map.fetch!(b, field),
           b.total_requests
         )}
      end)

    total_seconds = a.interval_seconds + b.interval_seconds

    a
    |> Map.merge(counters)
    |> Map.merge(overheads)
    |> Map.merge(latency)
    |> Map.merge(%{
      max_requests_per_second: max(a.max_requests_per_second, b.max_requests_per_second),
      requests_per_second:
        if(total_seconds > 0, do: counters.total_requests / total_seconds, else: 0.0),
      interval_seconds: total_seconds,
      snapshot_count: a.snapshot_count + b.snapshot_count
    })
  end

  defp aggregate_system_snapshots([]), do: empty_system_metrics()

  defp aggregate_system_snapshots(snapshots) do
    counters =
      Map.new(
        [
          :secure_handshakes,
          :secure_refusals,
          :preamble_ok,
          :preamble_refused,
          :client_cert_refusals,
          :plaintext_refusals,
          :reverse_accepts,
          :reverse_handshake_refusals,
          :reverse_unattributed_refusals,
          :admission_rejected,
          :accept_worker_rejected,
          :recording_errors,
          :db_queue_samples,
          :db_traffic_queue_samples,
          :db_main_queue_timeouts,
          :db_traffic_queue_timeouts
        ],
        &{&1, sum_field(snapshots, &1)}
      )

    depth =
      Map.new(Map.values(@buffer_prefixes), fn prefix ->
        {prefix,
         %{
           min: snapshots |> Enum.map(&Map.get(&1, :"#{prefix}_depth_min", 0)) |> Enum.min(),
           avg: simple_avg(snapshots, :"#{prefix}_depth_avg"),
           max: max_field(snapshots, :"#{prefix}_depth_max") |> trunc()
         }}
      end)

    Map.merge(counters, %{
      secure_handshake_avg: weighted_avg(snapshots, :secure_handshake_avg, :secure_handshakes),
      secure_handshake_p95: weighted_avg(snapshots, :secure_handshake_p95, :secure_handshakes),
      secure_handshake_p95_worst: max_field(snapshots, :secure_handshake_p95),
      db_queue_avg: weighted_avg(snapshots, :db_queue_avg, :db_queue_samples),
      db_queue_p95: weighted_avg(snapshots, :db_queue_p95, :db_queue_samples),
      db_queue_max: max_field(snapshots, :db_queue_max),
      db_traffic_queue_avg:
        weighted_avg(snapshots, :db_traffic_queue_avg, :db_traffic_queue_samples),
      db_traffic_queue_p95:
        weighted_avg(snapshots, :db_traffic_queue_p95, :db_traffic_queue_samples),
      db_traffic_queue_max: max_field(snapshots, :db_traffic_queue_max),
      # Backlog is a gauge: averaging the per-minute averages is the honest
      # summary, and the worst sample in the range is what a reader wants.
      db_traffic_pool_queue_avg: simple_avg(snapshots, :db_traffic_pool_queue_avg),
      db_traffic_pool_queue_max: snapshots |> max_field(:db_traffic_pool_queue_max) |> trunc(),
      depth: depth,
      nodes: snapshots |> Enum.map(& &1.node) |> Enum.uniq() |> Enum.sort(),
      snapshot_count: length(snapshots)
    })
  end

  @doc false
  def empty_system_metrics do
    %{
      secure_handshakes: 0,
      secure_handshake_avg: 0.0,
      secure_handshake_p95: 0.0,
      secure_handshake_p95_worst: 0.0,
      secure_refusals: 0,
      preamble_ok: 0,
      preamble_refused: 0,
      client_cert_refusals: 0,
      plaintext_refusals: 0,
      reverse_accepts: 0,
      reverse_handshake_refusals: 0,
      reverse_unattributed_refusals: 0,
      admission_rejected: 0,
      accept_worker_rejected: 0,
      db_queue_avg: 0.0,
      db_queue_p95: 0.0,
      db_queue_max: 0.0,
      db_queue_samples: 0,
      db_traffic_queue_avg: 0.0,
      db_traffic_queue_p95: 0.0,
      db_traffic_queue_max: 0.0,
      db_traffic_queue_samples: 0,
      db_main_queue_timeouts: 0,
      db_traffic_queue_timeouts: 0,
      db_traffic_pool_queue_avg: 0.0,
      db_traffic_pool_queue_max: 0,
      recording_errors: 0,
      depth: Map.new(Map.values(@buffer_prefixes), &{&1, %{min: 0, avg: 0.0, max: 0}}),
      nodes: [],
      snapshot_count: 0
    }
  end

  defp sum_field(rows, field) do
    Enum.reduce(rows, 0, fn row, acc -> acc + (Map.get(row, field) || 0) end)
  end

  defp max_field(rows, field) do
    rows
    |> Enum.map(&((Map.get(&1, field) || 0) / 1.0))
    |> Enum.max(fn -> 0.0 end)
  end

  # Only reached from `aggregate_system_snapshots/1`, which has its own []
  # clause — so `rows` is always non-empty here.
  defp simple_avg(rows, field) do
    Enum.reduce(rows, 0.0, fn row, acc -> acc + (Map.get(row, field) || 0) end) / length(rows)
  end

  defp weighted_avg(rows, value_field, weight_field) do
    {sum, weight} =
      Enum.reduce(rows, {0.0, 0}, fn row, {sum, weight} ->
        w = Map.get(row, weight_field) || 0
        v = Map.get(row, value_field) || 0
        {sum + v * w, weight + w}
      end)

    if weight > 0, do: sum / weight, else: 0.0
  end

  defp weight_two(_v1, 0, v2, w2) when w2 > 0, do: v2 / 1.0
  defp weight_two(v1, w1, _v2, 0) when w1 > 0, do: v1 / 1.0
  defp weight_two(_v1, 0, _v2, 0), do: 0.0
  defp weight_two(v1, w1, v2, w2), do: (v1 * w1 + v2 * w2) / (w1 + w2)

  # ------------------------------------------------------------------
  # Database queries
  # ------------------------------------------------------------------

  defp load_db_snapshots(tenant_id, from_time, to_time, node) do
    opts = [actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id]

    case PerformanceMetricSnapshot.for_tenant_in_range(
           %{tenant_id: tenant_id, from_time: from_time, to_time: to_time},
           opts
         ) do
      {:ok, snapshots} ->
        for_node(snapshots, node)

      {:error, error} ->
        Logger.error("Failed to load performance metric snapshots: #{inspect(error)}")
        []
    end
  end

  # Narrow a loaded row set to one node.
  #
  # `node` is nullable on `performance_metric_snapshots` and was never
  # backfilled, so a row predating the column has a genuinely unknown writer.
  # Those rows are dropped by an equality filter, which is the honest answer:
  # they cannot be claimed for the selected node. They stay visible under the
  # unfiltered view.
  defp for_node(snapshots, nil), do: snapshots
  defp for_node(snapshots, node), do: Enum.filter(snapshots, &(Map.get(&1, :node) == node))

  # Is the selection this very node (or no selection at all)? Live, in-memory
  # state belongs to this node only, so everything derived from it is valid
  # exactly when this holds.
  defp own_node?(nil), do: true
  defp own_node?(node), do: node == to_string(Node.self())

  defp load_all_db_snapshots(from_time, to_time) do
    import Ash.Query

    alias AlterneraProxy.Partition.UUIDv7
    from_id = UUIDv7.from_datetime(from_time)

    query =
      PerformanceMetricSnapshot
      |> filter(id >= ^from_id)

    query =
      if to_time do
        to_id = UUIDv7.upper_bound(to_time)
        filter(query, id <= ^to_id)
      else
        query
      end

    query = sort(query, id: :asc)

    case Ash.read(query, actor: AlterneraProxy.SystemActor.new()) do
      {:ok, snapshots} ->
        snapshots

      {:error, error} ->
        Logger.error("Failed to load global performance metric snapshots: #{inspect(error)}")
        []
    end
  end

  defp load_system_snapshots(from_time, to_time, node \\ nil) do
    case SystemMetricSnapshot.in_range(%{from_time: from_time, to_time: to_time},
           actor: AlterneraProxy.SystemActor.new()
         ) do
      {:ok, snapshots} ->
        for_node(snapshots, node)

      {:error, error} ->
        Logger.error("Failed to load system metric snapshots: #{inspect(error)}")
        []
    end
  end

  # ------------------------------------------------------------------
  # Broadcast
  # ------------------------------------------------------------------

  # Per-minute timeline payload. Deliberately narrow — the chart needs the
  # series columns, not the whole row.
  defp broadcast_payload(snapshot, tenant_id, interval_seconds) do
    %{
      tenant_id: tenant_id,
      snapshot_at: snapshot.snapshot_at,
      interval_seconds: interval_seconds,
      total_requests: snapshot.total_requests,
      requests_per_second:
        if(interval_seconds > 0, do: snapshot.total_requests / interval_seconds, else: 0.0),
      max_requests_per_second: snapshot.max_requests_per_second || 0,
      responses_5xx: snapshot.responses_5xx,
      front_door_refusals: snapshot.front_door_refusals,
      latency_avg: snapshot.latency_avg,
      latency_p50: snapshot.latency_p50,
      latency_p95: snapshot.latency_p95,
      latency_p99: snapshot.latency_p99,
      latency_max: snapshot.latency_max,
      ssl_handshake_avg: snapshot.ssl_handshake_avg,
      ssl_handshake_p95: snapshot.ssl_handshake_p95,
      upstream_handshake_avg: snapshot.upstream_handshake_avg,
      upstream_handshake_p95: snapshot.upstream_handshake_p95,
      ws_messages_c2u: snapshot.ws_messages_c2u,
      ws_messages_u2c: snapshot.ws_messages_u2c,
      ws_bytes_c2u: snapshot.ws_bytes_c2u,
      ws_bytes_u2c: snapshot.ws_bytes_u2c
    }
  end

  defp zero_broadcast_payload(tenant_id, snapshot_at) do
    %{
      tenant_id: tenant_id,
      snapshot_at: snapshot_at,
      interval_seconds: 60,
      total_requests: 0,
      requests_per_second: 0.0,
      max_requests_per_second: 0,
      responses_5xx: 0,
      front_door_refusals: 0,
      latency_avg: 0.0,
      latency_p50: 0.0,
      latency_p95: 0.0,
      latency_p99: 0.0,
      latency_max: 0.0,
      ssl_handshake_avg: 0.0,
      ssl_handshake_p95: 0.0,
      upstream_handshake_avg: 0.0,
      upstream_handshake_p95: 0.0,
      ws_messages_c2u: 0,
      ws_messages_u2c: 0,
      ws_bytes_c2u: 0,
      ws_bytes_u2c: 0
    }
  end

  defp broadcast_metrics_snapshot(snapshots) do
    Enum.each(snapshots, fn snapshot_data ->
      tenant_id_str = AlterneraProxy.StreamTypes.normalize_tenant_id(snapshot_data.tenant_id)
      stream_type = AlterneraProxy.StreamTypes.metrics_snapshots(tenant_id_str)

      StreamBuffer.add_message(
        stream_type,
        {:metrics_snapshot, snapshot_data},
        %{tenant_id: tenant_id_str}
      )
    end)
  end

  # One sample of everything the 5s tick needs, taken before the subscriber
  # check so the gauge fold never depends on someone watching. The registry
  # walks and per-holder capacity calls are paid once and shared with the
  # broadcast below.
  defp sample_pool_gauges do
    # Read before the registries: the tab compares it with when it last read
    # them itself, so a pool spawned during the walk can only make this
    # sample look older, never newer.
    sampled_at = System.monotonic_time()
    pool_stats = PoolStats.get_stats()
    http2_stats = PoolStats.get_http2_connection_stats()
    budget_by_tenant = Map.new(StreamBudget.stats(), &{&1.tenant_id, &1})

    rows_by_tenant =
      pool_stats.pools
      |> Enum.map(& &1.tenant_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Map.new(&{&1, tenant_pool_rows(&1, pool_stats, http2_stats)})

    %{
      sampled_at: sampled_at,
      pool_stats: pool_stats,
      http2_stats: http2_stats,
      budget_by_tenant: budget_by_tenant,
      rows_by_tenant: rows_by_tenant
    }
  end

  defp fold_tenant_gauges(state, samples) do
    tenant_ids =
      (Map.keys(samples.rows_by_tenant) ++ Map.keys(samples.budget_by_tenant)) |> Enum.uniq()

    Enum.reduce(tenant_ids, state, fn tenant_id, acc ->
      counts = samples.rows_by_tenant |> Map.get(tenant_id, []) |> pool_counts()
      budget = Map.get(samples.budget_by_tenant, tenant_id)

      if empty_pool_sample?(counts, budget) do
        acc
      else
        update_in(
          acc.metrics,
          &update_tenant(&1, tenant_id, fn window ->
            apply_pool_gauges(window, counts, budget)
          end)
        )
      end
    end)
  end

  defp pool_counts(rows) do
    %{
      hosts: length(rows),
      http1_live: Enum.sum(Enum.map(rows, & &1.http1_count)),
      http1_registered: Enum.sum(Enum.map(rows, & &1.http1_registered)),
      http2_live: Enum.sum(Enum.map(rows, & &1.http2_count)),
      http2_registered: Enum.sum(Enum.map(rows, & &1.http2_registered))
    }
  end

  # An all-zero sample is NOT folded. A gauge with samples makes the window
  # non-empty, so folding zeros would mint a snapshot row every minute for
  # every tenant that has ever existed.
  defp empty_pool_sample?(counts, budget) do
    counts.hosts == 0 and counts.http1_registered == 0 and counts.http2_registered == 0 and
      (is_nil(budget) or budget.active == 0)
  end

  defp apply_pool_gauges(window, counts, budget) do
    window
    |> bump(:pool_hosts, counts.hosts)
    |> bump(:pool_http1_live, counts.http1_live)
    |> bump(:pool_http1_registered, counts.http1_registered)
    |> bump(:pool_http2_live, counts.http2_live)
    |> bump(:pool_http2_registered, counts.http2_registered)
    |> apply_budget_gauges(budget)
  end

  defp apply_budget_gauges(window, nil), do: window

  defp apply_budget_gauges(window, budget) do
    window
    |> bump(:stream_budget_active, budget.active)
    |> bump(:stream_budget_budget, budget.budget)
  end

  defp broadcast_pool_stats(tenant_ids, metrics, samples, instance_health) do
    Enum.each(tenant_ids, fn tenant_id_str ->
      stream_type = AlterneraProxy.StreamTypes.pool_stats(tenant_id_str)

      tenant_pool_stats =
        build_tenant_pool_stats(tenant_id_str, samples, metrics, instance_health)

      StreamBuffer.add_message(
        stream_type,
        {:pool_stats_update, tenant_pool_stats},
        %{tenant_id: tenant_id_str}
      )
    end)
  end

  # The per-host rows for one tenant. Single source of truth: the live pane
  # and the persisted gauges are both counted here, so they can never disagree.
  defp tenant_pool_rows(tenant_id, pool_stats, http2_stats) do
    pool_stats.pools
    |> Enum.filter(fn pool -> pool.tenant_id == tenant_id end)
    |> Enum.group_by(&{&1.host, &1.port})
    |> Enum.map(fn {{host, port}, pools} ->
      http1_pools = Enum.filter(pools, &(&1.protocol == :http1))

      # Count live HTTP/1.1 pools (check if process exists)
      http1_live = Enum.count(http1_pools, fn pool -> pool_pid(pool.pool_name) != nil end)

      http2_host_stats =
        Enum.find(http2_stats.hosts, fn h ->
          h.tenant_id == tenant_id && h.host == host && h.port == port
        end)

      # HTTP/2 counts from the detailed stats (more accurate than pool_stats)
      {http2_live, http2_total} =
        if http2_host_stats do
          live = Enum.count(http2_host_stats.pools, fn p -> p.capacity[:status] == :connected end)

          {live, length(http2_host_stats.pools)}
        else
          {0, 0}
        end

      %{
        host: host,
        port: port,
        http1_count: http1_live,
        http1_registered: length(http1_pools),
        http2_count: http2_live,
        http2_registered: http2_total,
        total_pools: http1_live + http2_live
      }
    end)
    |> Enum.sort_by(& &1.total_pools, :desc)
  end

  defp build_tenant_pool_stats(tenant_id, samples, metrics, instance_health) do
    tenant_pools = Map.get(samples.rows_by_tenant, tenant_id, [])

    pool_config =
      if tenant_id do
        AlterneraProxy.Settings.get_pool_config(tenant_id)
      else
        SettingsDefaults.pool_defaults()
      end

    counts = pool_counts(tenant_pools)

    summary = %{
      total_http1_pools: counts.http1_live,
      total_http2_pools: counts.http2_live,
      # Registered outlives live until the idle timeout; the timeline's live
      # tick plots both, so carry both rather than re-deriving them there.
      total_http1_registered: counts.http1_registered,
      total_http2_registered: counts.http2_registered,
      total_hosts: counts.hosts
    }

    # Computed from the passed-in accumulator rather than a GenServer call —
    # this runs INSIDE the GenServer, so calling itself would deadlock.
    # `:no_update` tells the tab to keep its last known values instead of
    # blanking to zero between flushes.
    window = Map.get(metrics.tenants, tenant_id)

    perf_metrics =
      if window && not empty_window?(window) do
        aggregate_db_snapshots([tenant_snapshot_attrs(window, nil, 60)])
      else
        :no_update
      end

    %{
      tenant_id: tenant_id,
      timestamp: DateTime.utc_now(),
      # When the registries were read (`System.monotonic_time/0`, this node).
      # `timestamp` is when the payload was built, after the fold, which can
      # be well after the read on a loaded node.
      sampled_at: samples.sampled_at,
      pools: tenant_pools,
      summary: summary,
      pool_config: pool_config,
      perf_metrics: perf_metrics,
      stream_budget: build_stream_budget_stats(),
      held_bytes_budget: HeldBytesBudget.stats(),
      memory_pressure: build_memory_pressure_stats(),
      instance_health: instance_health,
      system: system_live_view(metrics.system)
    }
  end

  # The 5s half of instance-health sampling. The socket walk lives here rather
  # than on the 500ms tick because classifying every port is O(ports), and this
  # tick is already walking the pool registries.
  #
  # It also assembles the live sample. Memory and counts are re-read fresh so
  # the tile is current even before the first 500ms tick has landed; CPU can
  # only come from the folded reading, because a utilisation figure needs two
  # readings and this tick has just one.
  defp fold_instance_5s(state, samples) do
    # The ceiling is normally settled once per flush, but at boot the memory
    # reader has usually not polled yet, so `init/1` gets nothing and the tile
    # would read "unknown" for up to a whole minute after every restart. Retry
    # on this tick for as long as it is still unknown, then leave it alone.
    state =
      if state.memory_ceiling do
        state
      else
        %{state | memory_ceiling: InstanceHealth.memory_ceiling()}
      end

    sockets = InstanceHealth.socket_ports()
    connections = live_connection_count(samples)
    memory = InstanceHealth.sample_memory()
    counts = InstanceHealth.sample_counts()

    state =
      if state.enabled do
        update_in(state.metrics.system, &bump(&1, :socket_ports, sockets))
      else
        state
      end

    live = %{
      node: to_string(Node.self()),
      cpu: cpu_live_view(state.last_instance_sample),
      memory: memory_live_view(memory, state.memory_ceiling),
      ports: %{
        count: counts.port_count,
        limit: counts.port_limit,
        sockets: sockets,
        connections: connections,
        # Sockets per connection, NOT a connection count: a TLS connection
        # holds more than one port, so a healthy proxy sits above 1. A ratio
        # climbing while connections stay flat is the leak.
        ratio: if(connections > 0, do: Float.round(sockets / connections, 2))
      },
      processes: %{count: counts.process_count, limit: counts.process_limit},
      reductions: reductions_live_view(state)
    }

    %{state | instance_health_last: live}
  end

  @doc """
  The fewest requests a window must hold before its reductions per request
  is shown. The node runs background work (the dashboard, Oban, the
  recorders) whether or not traffic flows, and divided by a handful of
  requests that reads as a cost the requests never had.
  """
  @spec reductions_min_requests() :: pos_integer()
  def reductions_min_requests, do: @reductions_min_requests

  # The current window so far, for the live tile: the node's rate, and its
  # cost per request once the window holds `@reductions_min_requests`. nil
  # while collection is off, when the window accumulates nothing.
  defp reductions_live_view(%__MODULE__{enabled: true, start_time: start} = state)
       when is_integer(start) do
    elapsed_s = (System.monotonic_time(:millisecond) - start) / 1000
    reductions = state.metrics.system.reductions
    requests = window_requests(state.metrics.tenants)

    %{
      per_second: if(elapsed_s >= 1, do: round(reductions / elapsed_s)),
      per_request: if(requests >= @reductions_min_requests, do: round(reductions / requests)),
      requests: requests,
      # Exchanges whose pipeline steps ran work outside the BEAM, which the
      # node's reductions leave out (`pipeline_outside`).
      outside:
        Enum.reduce(state.metrics.tenants, 0, fn {_id, w}, acc -> acc + w.pipeline_outside end)
    }
  end

  defp reductions_live_view(_state), do: nil

  defp cpu_live_view(%{cpu: cpu, load: load}) when is_map(cpu) do
    Map.merge(cpu, %{
      load_per_core: load && load.load_per_core,
      cpu_count: (load && load.cpu_count) || InstanceHealth.cpu_count()
    })
  end

  # No utilisation to show yet — the counters are off, or only one reading has
  # been taken. "Unavailable" is the honest tile; 0 % would say idle.
  defp cpu_live_view(_), do: %{available: false}

  defp memory_live_view(memory, ceiling) do
    {ceiling_bytes, ceiling_source} =
      case ceiling do
        {bytes, source} -> {bytes, source}
        _ -> {nil, nil}
      end

    Map.merge(memory, %{ceiling_bytes: ceiling_bytes, ceiling_source: ceiling_source})
  end

  # Everything currently open on this node, both legs. The inbound side is the
  # connection tracker; the outbound side is the live pool counts this tick
  # already sampled.
  defp live_connection_count(samples) do
    outbound =
      samples.rows_by_tenant
      |> Map.values()
      |> List.flatten()
      |> Enum.reduce(0, fn row, acc -> acc + row.http1_count + row.http2_count end)

    ConnectionTracker.count() + outbound
  rescue
    e ->
      # Never silent: without a count there is no sockets-per-connection ratio,
      # and a shape change here would retire the leak signal with no trace.
      # Warned once per VM rather than every 5s.
      warn_connection_count_once(Exception.message(e))
      0
  end

  defp warn_connection_count_once(detail) do
    key = {__MODULE__, :connection_count_warned}

    if :persistent_term.get(key, false) do
      :ok
    else
      :persistent_term.put(key, true)

      Logger.warning(
        "[InstanceHealth] live connection count unavailable, " <>
          "socket ratio will read as unknown: #{detail}"
      )
    end
  end

  @doc """
  The latest instance-health sample for THIS node, or `nil` before the first
  5s tick.

  The same cached map the 5s broadcast carries, so a tile rendered from the
  broadcast and one rendered from a direct read can never disagree.
  """
  @spec instance_health() :: map() | nil
  def instance_health do
    ensure_started()
    GenServer.call(__MODULE__, :instance_health)
  catch
    :exit, _ -> nil
  end

  # The installation-global slice of the CURRENT window, so the tab's
  # front-door and recording sections have a live value between flushes.
  defp system_live_view(system) do
    %{
      node: to_string(Node.self()),
      secure_handshakes: system.secure_handshakes,
      secure_refusals: system.secure_refusals,
      reverse_accepts: system.reverse_accepts,
      reverse_handshake_refusals: system.reverse_handshake_refusals,
      reverse_unattributed_refusals: system.reverse_unattributed_refusals,
      admission_rejected: system.admission_rejected,
      accept_worker_rejected: system.accept_worker_rejected,
      plaintext_refusals: system.plaintext_refusals,
      client_cert_refusals: system.client_cert_refusals,
      recording_errors: system.recording_errors,
      db_main_queue_timeouts: system.db_main_queue_timeouts,
      db_traffic_queue_timeouts: system.db_traffic_queue_timeouts,
      depth: Map.new(system.depth, fn {prefix, gauge} -> {prefix, fold_gauge(gauge)} end),
      # The current minute's backlogs, so the Queues timeline has a live point
      # before the flush settles it.
      queues: %{
        inbound: fold_gauge(system.inbound_queue),
        outbound_http1: fold_gauge(system.outbound_http1_queue),
        outbound_http2_streams: fold_gauge(system.outbound_http2_streams),
        db_main: fold_gauge(system.db_main_pool_queue),
        db_traffic: fold_gauge(system.db_traffic_pool_queue)
      }
    }
  end

  defp build_stream_budget_stats do
    stats = StreamBudget.stats()
    initial = StreamBudget.initial_budget()

    total_active = Enum.reduce(stats, 0, fn %{active: a}, acc -> acc + a end)

    current_budget =
      case stats do
        [] -> initial
        tenants -> Enum.min_by(tenants, & &1.budget) |> Map.get(:budget)
      end

    %{
      active_streams: total_active,
      budget: current_budget,
      initial: initial,
      tenant_count: length(stats),
      # Since-boot cumulative claims the janitor released from dead claimants
      # — nonzero means something is killing handlers that hold budget slots
      # mid-request. Read from StreamBudget (not the metrics map, which
      # resets on every periodic flush).
      reclaimed: StreamBudget.total_reclaimed()
    }
  end

  defp build_memory_pressure_stats do
    {available, total} = MemoryPressure.read_system_memory()
    window_bytes = FlowControlConfig.effective_window_bytes()

    %{
      window_bytes: window_bytes,
      available_bytes: available,
      total_bytes: total
    }
  end

  # ------------------------------------------------------------------
  # Telemetry handler wiring
  # ------------------------------------------------------------------

  defp attach_handlers do
    :telemetry.attach_many(
      "perf-metrics",
      subscribed_events(),
      &__MODULE__.handle_telemetry_event/4,
      nil
    )
  end

  defp detach_handlers do
    :telemetry.detach("perf-metrics")
  end

  @doc false
  # Public handler for telemetry events (must be public for telemetry to call it)
  #
  # Runs in the EMITTING process. The per-request events are counted right
  # here (see `accumulate/3`); only the rare ones become a message.
  def handle_telemetry_event(event, measurements, metadata, _config) do
    case accumulate(event, measurements, metadata) do
      :ok ->
        :ok

      :rare ->
        case Process.whereis(@name) do
          nil -> :ok
          pid -> send(pid, {:telemetry_event, event, measurements, metadata})
        end
    end
  end

  # ------------------------------------------------------------------
  # Per-request events — counted by the caller, never queued.
  #
  # One clause per event that fires per request, per WebSocket message or per
  # DB query. Each writes what the matching `classify/3` clause used to fold
  # into the window, and `absorb/1` folds it in later. An event that is NOT
  # listed here falls through to `:rare` and takes the message path, which is
  # fine for anything that fires per connection or less.
  #
  # The DB query events are here for their size as much as their rate: Ecto's
  # metadata carries the query's parameters and result, 19,404 words per
  # `traffic_repo.query` on a recording bulk insert, and the message path
  # copied all of it to read `queue_time` out of it.
  # ------------------------------------------------------------------

  defp accumulate([:alternera_proxy, :hot_path, :total_request], %{duration: d}, meta) do
    with_tenant(meta, fn tenant_id ->
      protocol_key = if meta[:protocol] == :http2, do: :http2_requests, else: :http1_requests

      # Resolved once and threaded in: this clause writes up to five rows, and
      # nothing here yields, so every one of them would otherwise re-run the
      # same `:erlang.system_info(:scheduler_id)` BIF for the same answer.
      shard = MetricsAccumulator.shard()

      MetricsAccumulator.count(tenant_id, :total_requests, 1, shard)
      MetricsAccumulator.count(tenant_id, protocol_key, 1, shard)

      if status_key = status_class_key(meta[:status_class]),
        do: MetricsAccumulator.count(tenant_id, status_key, 1, shard)

      # Feature 038 (FR-009): an aborted exchange is a request, not a latency
      # sample — its duration is time nobody waited for (the `:h2_acquire`
      # rule, for the same reason). Emitters that predate the key are delivered.
      if Map.get(meta, :completed?, true),
        do: MetricsAccumulator.histogram(tenant_id, :latency, d, shard)

      MetricsAccumulator.rps(tenant_id, System.system_time(:second), shard)
    end)
  end

  defp accumulate([:alternera_proxy, :pool, :checkout], %{duration: d}, meta),
    do: with_tenant(meta, &MetricsAccumulator.histogram(&1, :checkout, d))

  # Only a SUCCESSFUL acquire is a latency sample: a failed one is a full
  # connect-timeout wait and would swamp the figure (same rule as the H1
  # checkout tile).
  defp accumulate([:alternera_proxy, :streaming, :h2_holder, :acquire], %{duration: d}, meta) do
    if meta[:result] == :ok,
      do: with_tenant(meta, &MetricsAccumulator.histogram(&1, :h2_acquire, d)),
      else: :ok
  end

  # The holder's event, not the codec twin: the codec's fires only for
  # inbound-HTTP/2 traffic, while the holder's covers every upstream stream
  # including H1→H2 bridged ones (contract AMENDMENT 3).
  defp accumulate([:alternera_proxy, :streaming, :h2_holder, :stream, :open], _m, meta),
    do: with_tenant(meta, &MetricsAccumulator.count(&1, :h2_streams_opened))

  defp accumulate([:alternera_proxy, :hot_path, :authentication], %{duration: d}, meta),
    do: with_tenant(meta, &MetricsAccumulator.histogram(&1, :overhead_auth, d))

  defp accumulate([:alternera_proxy, :hot_path, :test_matching], %{duration: d}, meta),
    do: with_tenant(meta, &MetricsAccumulator.histogram(&1, :overhead_test_matching, d))

  defp accumulate([:alternera_proxy, :pipelines, :apply, :stop], %{duration: d}, meta),
    do: with_tenant(meta, &MetricsAccumulator.histogram(&1, :overhead_routing, d))

  defp accumulate(
         [:alternera_proxy, :pipelines, :exchange],
         %{match_us: match, request_us: request, response_us: response} = m,
         meta
       ) do
    with_tenant(meta, fn tenant_id ->
      shard = MetricsAccumulator.shard()
      MetricsAccumulator.count(tenant_id, :pipeline_exchanges, 1, shard)
      MetricsAccumulator.histogram(tenant_id, :pipeline_match, match, shard)
      MetricsAccumulator.histogram(tenant_id, :pipeline_request, request, shard)
      MetricsAccumulator.histogram(tenant_id, :pipeline_response, response, shard)
      # Part of request and response, not a fourth piece of the total.
      MetricsAccumulator.histogram(
        tenant_id,
        :pipeline_outbound,
        Map.get(m, :outbound_us, 0),
        shard
      )

      MetricsAccumulator.histogram(
        tenant_id,
        :pipeline_reductions,
        Map.get(m, :reductions, 0),
        shard
      )

      if Map.get(m, :outside, 0) > 0,
        do: MetricsAccumulator.count(tenant_id, :pipeline_outside, 1, shard)

      for %{id: pipeline_id, request_us: request_us, response_us: response_us} = cost <-
            Map.get(meta, :pipelines, []),
          is_binary(pipeline_id) do
        scope = {tenant_id, pipeline_id}

        # An inline Async scope's run is counted apart: a failed one as
        # `async_failed`, and neither as a match nor in the request costs.
        if Map.get(cost, :async?) == true do
          if Map.get(cost, :failed?) == true,
            do: MetricsAccumulator.count(scope, :async_failed, 1, shard)
        else
          MetricsAccumulator.count(scope, :matched, 1, shard)

          if Map.get(cost, :failed?) == true,
            do: MetricsAccumulator.count(scope, :failed, 1, shard)

          MetricsAccumulator.histogram(scope, :request, request_us, shard)
          MetricsAccumulator.histogram(scope, :response, response_us, shard)
          MetricsAccumulator.histogram(scope, :reductions, Map.get(cost, :reductions, 0), shard)

          if Map.get(cost, :outside?) == true,
            do: MetricsAccumulator.count(scope, :outside, 1, shard)
        end

        for %{step_id: step_id, plugin: plugin, phase: phase} <- Map.get(cost, :timeouts, []) do
          MetricsAccumulator.count(
            scope,
            step_timeout(step_id, plugin, phase, :stopped),
            1,
            shard
          )
        end
      end
    end)
  end

  # Without its three times the event is not one `Streaming.Recording`
  # emits. Raising here would get the whole handler detached until the next
  # flush re-attaches it, losing every other metric meanwhile: log it and
  # count nothing.
  defp accumulate([:alternera_proxy, :pipelines, :exchange], m, _meta) do
    Logger.error(
      "PerformanceMetrics: pipeline exchange event without its times: #{inspect(Map.keys(m))}"
    )

    :ok
  end

  defp accumulate([:alternera_proxy, :pipelines, :execution, :written], %{count: n}, meta) do
    with_tenant(meta, fn tenant_id ->
      MetricsAccumulator.count(tenant_id, :pipeline_executions_written, n)

      case meta[:pipeline_id] do
        pipeline_id when is_binary(pipeline_id) ->
          MetricsAccumulator.count({tenant_id, pipeline_id}, :executions_written, n)

        _none ->
          :ok
      end
    end)
  end

  # A killed step's outcome went with its process, so the exchange event
  # above never lists it: the codec that served the failure reports it.
  defp accumulate([:alternera_proxy, :pipelines, :step, :killed], _m, meta) do
    with_tenant(meta, fn tenant_id ->
      case meta[:pipeline_id] do
        pipeline_id when is_binary(pipeline_id) ->
          MetricsAccumulator.count(
            {tenant_id, pipeline_id},
            step_timeout(meta[:step_id], meta[:plugin], meta[:phase], :killed)
          )

        _none ->
          :ok
      end
    end)
  end

  # An Async step that started a run, or found no slot free.
  defp accumulate([:alternera_proxy, :pipelines, :async], m, meta) do
    key =
      case meta[:outcome] do
        :started -> :async_started
        :refused -> :async_refused
        :skipped -> :async_skipped
        _other -> nil
      end

    with_tenant(meta, fn tenant_id ->
      case {meta[:pipeline_id], key} do
        {pipeline_id, key} when is_binary(pipeline_id) and is_atom(key) and not is_nil(key) ->
          MetricsAccumulator.count({tenant_id, pipeline_id}, key, Map.get(m, :count, 1))

        _none ->
          :ok
      end
    end)
  end

  defp accumulate([:alternera_proxy, :streaming, :websocket, :message], m, meta) do
    key =
      case meta[:direction] do
        :c2u -> :ws_messages_c2u
        :u2c -> :ws_messages_u2c
        _ -> nil
      end

    if key,
      do: with_tenant(meta, &MetricsAccumulator.count(&1, key, Map.get(m, :count, 1))),
      else: :ok
  end

  # Ecto reports times in native units; the rest of this module is µs.
  #
  # A checkout DROPPED from the pool queue reaches us here too: db_connection
  # keeps the meter on a checkout error, so Ecto still emits this event with
  # `queue_time` set and `result` an error. That is the only place the shed
  # work is observable — count it, or a saturated pool looks like nothing but
  # a slightly worse percentile.
  defp accumulate([:alternera_proxy, :traffic_repo, :query], measurements, meta),
    do: accumulate_db_query(:db_traffic_queue, :db_traffic_queue_timeouts, measurements, meta)

  defp accumulate([:alternera_proxy, :repo, :query], measurements, meta),
    do: accumulate_db_query(nil, :db_main_queue_timeouts, measurements, meta)

  defp accumulate(_event, _measurements, _meta), do: :rare

  # Every DB query lands in `db_queue`; a repo with its own series also lands
  # there, and a dropped checkout bumps that repo's timeout counter. Kept as
  # one builder so adding a pool means adding a clause above, not another
  # conditional inside a shared one.
  defp accumulate_db_query(own_series, timeout_key, measurements, meta) do
    queue_us =
      measurements
      |> Map.get(:queue_time, 0)
      |> System.convert_time_unit(:native, :microsecond)

    MetricsAccumulator.histogram(:system, :db_queue, queue_us)
    if own_series, do: MetricsAccumulator.histogram(:system, own_series, queue_us)
    if queue_timeout?(meta), do: MetricsAccumulator.count(:system, timeout_key)
    :ok
  end

  # An event whose metadata has no tenant_id is DROPPED rather than spread
  # across tenants (the `update_tenant/3` rule).
  defp with_tenant(meta, fun) do
    case meta[:tenant_id] do
      tenant_id when is_binary(tenant_id) -> fun.(tenant_id)
      _ -> :ok
    end

    :ok
  end

  # A pipeline window's step-timeout counter: one per step, plugin, phase
  # and how the step was stopped (`:killed` by the watchdog, `:stopped` at
  # its timeout by itself), folded into the window's `step_timeouts` map.
  defp step_timeout(step_id, plugin, phase, stopped_by),
    do: {:step_timeout, step_id, plugin, phase, stopped_by}

  # ------------------------------------------------------------------
  # Folding the accumulator into the windows.
  #
  # Called wherever the windows are about to be read or flushed, so nothing
  # downstream knows the per-request numbers arrived by another road.
  # ------------------------------------------------------------------

  defp absorb(%__MODULE__{enabled: false} = state), do: state

  defp absorb(state) do
    metrics =
      Enum.reduce(MetricsAccumulator.drain(), state.metrics, fn
        {:system, scoped}, metrics ->
          %{metrics | system: absorb_scope(metrics.system, scoped)}

        {{tenant_id, pipeline_id} = key, scoped}, metrics
        when is_binary(tenant_id) and is_binary(pipeline_id) ->
          window = Map.get(metrics.pipelines, key) || new_pipeline_window()
          %{metrics | pipelines: Map.put(metrics.pipelines, key, absorb_scope(window, scoped))}

        {tenant_id, scoped}, metrics ->
          update_tenant(metrics, tenant_id, &absorb_scope(&1, scoped))
      end)

    %{state | metrics: metrics}
  end

  defp absorb_scope(window, %{counts: counts, rps: rps, histograms: histograms}) do
    window =
      Enum.reduce(counts, window, fn
        {{:step_timeout, step_id, plugin, phase, stopped_by}, n}, w ->
          Map.update!(w, :step_timeouts, fn timeouts ->
            Map.update(timeouts, {step_id, plugin, phase, stopped_by}, n, &(&1 + n))
          end)

        {key, n}, w ->
          Map.update!(w, key, &(&1 + n))
      end)

    # Histograms are taken by each drain, so each absorb ADDS what came in
    # since the last one, bucket by bucket.
    window =
      Enum.reduce(histograms, window, fn {key, histogram}, w ->
        Map.update!(w, key, &add_histograms(&1, histogram))
      end)

    if rps == %{} do
      window
    else
      Map.update!(window, :rps_buckets, &Map.merge(&1, rps, fn _second, a, b -> a + b end))
    end
  end

  defp add_histograms(window_histogram, histogram) do
    Map.merge(window_histogram, histogram, fn _bucket, {n0, s0}, {n, s} -> {n0 + n, s0 + s} end)
  end

  defp ensure_handlers_attached do
    attached? =
      Enum.any?(:telemetry.list_handlers([:alternera_proxy]), &(&1.id == "perf-metrics"))

    unless attached? do
      Logger.warning(
        "PerformanceMetrics: telemetry handler was detached (a handler raised) — re-attaching"
      )

      attach_handlers()
    end

    :ok
  end

  # Operator enable/disable toggle, persisted across process restarts (the
  # process state alone would silently revert to enabled on a crash-restart).
  @enabled_key {__MODULE__, :operator_enabled}

  defp persist_enabled(enabled?) when is_boolean(enabled?) do
    :persistent_term.put(@enabled_key, enabled?)
  end

  defp persisted_enabled? do
    :persistent_term.get(@enabled_key, true)
  end

  defp schedule_flush do
    Process.send_after(self(), :flush_to_db_periodic, @flush_interval_ms)
  end

  # Restart the flush interval: cancel whatever was pending and arm a fresh
  # full interval. Returns the new timer ref, so the caller cannot end up
  # without one.
  defp reschedule_flush(%__MODULE__{flush_timer: timer}) do
    if timer, do: Process.cancel_timer(timer)
    schedule_flush()
  end

  defp schedule_pool_stats_broadcast do
    Process.send_after(self(), :broadcast_pool_stats, @pool_stats_broadcast_interval_ms)
  end

  defp enabled? do
    AlterneraProxy.Licensing.feature_enabled?(:metrics)
  end

  defp ensure_started do
    if enabled?() do
      case Process.whereis(@name) do
        nil ->
          # Start unlinked so the GenServer survives even if the caller exits
          # (e.g., when called via RPC from the load test script)
          case GenServer.start(__MODULE__, [], name: @name) do
            {:ok, _pid} -> :ok
            {:error, {:already_started, _pid}} -> :ok
            error -> error
          end

        _pid ->
          :ok
      end
    else
      :disabled
    end
  end

  defp format_value(:error), do: "err"
  defp format_value(nil), do: "-"
  defp format_value(v), do: to_string(v)

  # `calculate_stats/1` returns floats throughout, so there is no integer path.
  defp format_us(us) when us >= 1000, do: "#{Float.round(us / 1000, 2)}ms"
  defp format_us(us), do: "#{Float.round(us, 1)}µs"

  defp format_bytes(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_bytes(bytes) when bytes < 1024 * 1024, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_bytes(bytes), do: "#{Float.round(bytes / (1024 * 1024), 2)} MB"

  # ------------------------------------------------------------------
  # Console report (FR-004)
  #
  # Sections follow the six operator questions the Metrics tab is organised
  # around: how much traffic, how fast, outbound health, WebSocket health,
  # front doors, recording. A section that measured nothing prints "no data"
  # rather than a block of zeros — the old report printed permanently-zero
  # WEBSOCKET / FLOW-CONTROL / H2-hot-path blocks fed by deleted emitters.
  # ------------------------------------------------------------------

  defp report_traffic(%{tenants: tenants}) do
    w = merge_tenant_windows(Map.values(tenants))

    IO.puts("\n  TRAFFIC")
    IO.puts("  " <> String.duplicate("-", 40))

    if w.total_requests == 0 do
      IO.puts("  No requests in the current window")
    else
      IO.puts("  Total requests: #{w.total_requests} (across #{map_size(tenants)} tenant(s))")
      IO.puts("  HTTP/1.1: #{w.http1_requests}   HTTP/2: #{w.http2_requests}")
      IO.puts("  Peak req/sec: #{max_rps(w.rps_buckets)}")

      IO.puts(
        "  Outcomes: 1xx=#{w.responses_1xx} 2xx=#{w.responses_2xx} 3xx=#{w.responses_3xx} " <>
          "4xx=#{w.responses_4xx} 5xx=#{w.responses_5xx}"
      )
    end
  end

  defp report_latency(%{tenants: tenants}) do
    w = merge_tenant_windows(Map.values(tenants))

    IO.puts("\n  SPEED (microseconds)")
    IO.puts("  " <> String.duplicate("-", 40))

    report_timing_line("Request latency", w.latency)
    report_timing_line("H1 pool checkout", w.checkout)
    report_timing_line("H2 acquire", w.h2_acquire)
    report_timing_line("TLS handshake (MITM, inbound)", w.ssl_handshake)
    report_timing_line("TLS handshake (upstream)", w.upstream_handshake)
    report_timing_line("Authentication", w.overhead_auth)
    report_timing_line("Pipelines", w.overhead_routing)
    report_timing_line("Test matching", w.overhead_test_matching)
  end

  defp report_outbound(%{tenants: tenants}) do
    w = merge_tenant_windows(Map.values(tenants))

    IO.puts("\n  OUTBOUND CONNECTIONS")
    IO.puts("  " <> String.duplicate("-", 40))

    IO.puts(
      "  HTTP/2 connections: opened=#{w.h2_connections_opened} " <>
        "closed=#{w.h2_connections_closed} failed=#{w.h2_connection_failures}"
    )

    IO.puts("  HTTP/2 streams: opened=#{w.h2_streams_opened} refused=#{w.h2_streams_refused}")

    IO.puts("  Protocol bridge: allowed=#{w.h2_bridge_allowed} refused=#{w.h2_bridge_refused}")

    IO.puts("  Send-queue overflows: #{w.h2_send_queue_overflows}")

    IO.puts(
      "  H1 pool: checkout_full=#{w.checkout_full_count} drain_failures=#{w.pool_drain_failures}"
    )
  end

  defp report_websocket(%{tenants: tenants}) do
    w = merge_tenant_windows(Map.values(tenants))

    IO.puts("\n  WEBSOCKET")
    IO.puts("  " <> String.duplicate("-", 40))

    if w.ws_sessions_opened == 0 and w.ws_upgrade_failures == 0 do
      IO.puts("  No WebSocket activity in the current window")
    else
      IO.puts(
        "  Sessions: opened=#{w.ws_sessions_opened} closed=#{w.ws_sessions_closed} " <>
          "upgrade_failures=#{w.ws_upgrade_failures}"
      )

      IO.puts("  Messages: c2u=#{w.ws_messages_c2u} u2c=#{w.ws_messages_u2c}")

      IO.puts("  Bytes: c2u=#{format_bytes(w.ws_bytes_c2u)} u2c=#{format_bytes(w.ws_bytes_u2c)}")

      report_timing_line("Upgrade latency", w.ws_upgrade)
    end
  end

  defp report_front_doors(%{tenants: tenants, system: s}) do
    merged = merge_tenant_windows(Map.values(tenants))
    tenant_refusals = merged.front_door_refusals

    IO.puts("\n  FRONT DOORS (installation-wide)")
    IO.puts("  " <> String.duplicate("-", 40))

    IO.puts(
      "  Secure ingress: handshakes=#{s.secure_handshakes} refusals=#{s.secure_refusals} " <>
        "cert_refusals=#{s.client_cert_refusals} plaintext_refusals=#{s.plaintext_refusals}"
    )

    IO.puts("  Relay preamble: ok=#{s.preamble_ok} refused=#{s.preamble_refused}")
    report_timing_line("Secure handshake", s.secure_handshake)

    IO.puts(
      "  Reverse proxy: accepts=#{s.reverse_accepts} " <>
        "handshake_refusals=#{s.reverse_handshake_refusals}"
    )

    IO.puts(
      "  Reverse refusals: tenant-attributed=#{tenant_refusals} " <>
        "unattributed=#{s.reverse_unattributed_refusals}"
    )

    # Completed reverse handshakes resolved a site, so they are the tenant's:
    # summed back up here for the installation-wide view.
    IO.puts("  Reverse handshakes (tenant-attributed): #{merged.reverse_handshakes}")
    report_timing_line("Reverse handshake", merged.reverse_handshake)

    IO.puts(
      "  Admission: rejected=#{s.admission_rejected} " <>
        "accept_worker_rejected=#{s.accept_worker_rejected} " <>
        "tenant_quota=#{merged.tenant_quota_rejections}"
    )
  end

  defp report_recording(%{system: s}) do
    IO.puts("\n  RECORDING PIPELINE")
    IO.puts("  " <> String.duplicate("-", 40))

    # Recording is backpressure-never-drop by design, so there is no drop
    # counter to report: health IS depth plus errors.
    Enum.each(s.depth, fn {prefix, gauge} ->
      folded = fold_gauge(gauge)

      if gauge.count == 0 do
        IO.puts("  #{prefix}: no depth samples")
      else
        IO.puts(
          "  #{prefix}: min=#{folded.min} avg=#{Float.round(folded.avg, 1)} max=#{folded.max}"
        )
      end
    end)

    IO.puts("  Buffer errors: #{s.recording_errors}")
  end

  defp report_db_queue(%{system: s}) do
    IO.puts("\n  DATABASE QUEUE TIME")
    IO.puts("  " <> String.duplicate("-", 40))
    report_timing_line("Queue time", s.db_queue)
    report_timing_line("Queue time (traffic)", s.db_traffic_queue)

    backlog = fold_gauge(s.db_traffic_pool_queue)
    IO.puts("  Traffic pool backlog: avg=#{Float.round(backlog.avg, 1)} max=#{backlog.max}")

    IO.puts(
      "  Checkout timeouts: traffic=#{s.db_traffic_queue_timeouts} main=#{s.db_main_queue_timeouts}"
    )
  end

  defp report_timing_line(label, empty) when empty == [] or empty == %{},
    do: IO.puts("  #{label}: no samples")

  defp report_timing_line(label, samples) do
    s = calculate_stats(samples)

    IO.puts(
      "  #{label}: n=#{s.count} avg=#{format_us(s.avg)} p50=#{format_us(s.p50)} " <>
        "p95=#{format_us(s.p95)} p99=#{format_us(s.p99)} max=#{format_us(s.max)}"
    )
  end

  defp print_periodic_stats do
    stats = pool_stats()

    db_main = stats.database[:main]
    db_traffic = stats.database[:traffic]
    inbound = stats.inbound
    outbound = stats.outbound

    timestamp = DateTime.utc_now() |> DateTime.to_time() |> Time.to_string()

    line =
      "[#{timestamp}] " <>
        "DB: main(r:#{db_main.ready},q:#{db_main.queue}) " <>
        "traffic(r:#{db_traffic.ready},q:#{db_traffic.queue}) | " <>
        "In: conn=#{inbound[:active_connections]} queue=#{inbound[:total_message_queue]} | " <>
        "Out: pools=#{outbound[:pool_count]} queue=#{outbound[:total_message_queue]}"

    IO.puts(line)
  end

  defp report_pool_stats(stats) do
    IO.puts("\n  DATABASE POOLS")
    IO.puts("  " <> String.duplicate("-", 40))

    Enum.each(stats.database, fn {name, s} ->
      ready = format_value(s.ready)
      queue = format_value(s.queue)
      IO.puts("  #{name}: ready=#{ready}, queue=#{queue}")
    end)

    IO.puts("\n  INBOUND (Client Connections)")
    IO.puts("  " <> String.duplicate("-", 40))
    a = stats.inbound

    IO.puts(
      "  Workers: #{format_value(a[:worker_count])} (active: #{format_value(a[:active_workers])})"
    )

    IO.puts("  Active connections: #{format_value(a[:active_connections])}")
    IO.puts("  Message queue total: #{format_value(a[:total_message_queue])}")

    IO.puts("\n  OUTBOUND CONNECTION POOLS (Mint)")
    IO.puts("  " <> String.duplicate("-", 40))
    u = stats.outbound
    IO.puts("  Pool count: #{format_value(u[:pool_count])}")
    IO.puts("  Message queue total: #{format_value(u[:total_message_queue])}")

    if u[:pools] && u[:pools] != [] do
      # Show top 5 pools by message queue
      top_pools =
        u[:pools]
        |> Enum.filter(&(&1.status == :alive))
        |> Enum.sort_by(&(&1[:message_queue_len] || 0), :desc)
        |> Enum.take(5)

      if top_pools != [] do
        IO.puts("  Top pools by queue:")

        Enum.each(top_pools, fn p ->
          IO.puts("    #{p.host}:#{p.port} (#{p.protocol}) - queue: #{p[:message_queue_len]}")
        end)
      end
    end
  end

  defp report_configuration do
    # Precedence: :proxy/:inbound (env var overrides) -> :proxy_defaults (config.exs)
    proxy_config = Application.get_env(:alternera_proxy, :proxy, [])
    proxy_defaults = Application.get_env(:alternera_proxy, :proxy_defaults, [])

    inbound_workers =
      Keyword.get(
        proxy_config,
        :accept_workers,
        Keyword.get(proxy_defaults, :accept_workers, 10)
      )

    inbound_config = Application.get_env(:alternera_proxy, :inbound, [])

    inbound_h2_max_streams =
      Keyword.get(
        inbound_config,
        :http2_max_concurrent_streams,
        Keyword.get(proxy_defaults, :inbound_http2_max_concurrent_streams, 128)
      )

    IO.puts("\n  CONFIGURATION")
    IO.puts("  " <> String.duplicate("-", 40))
    IO.puts("  Inbound:")
    IO.puts("    accept_worker_count: #{inbound_workers}")
    IO.puts("    http2_max_concurrent_streams: #{inbound_h2_max_streams}")

    # Show per-tenant pool settings for active tenants
    report_tenant_pool_settings()
  rescue
    _ ->
      IO.puts("\n  CONFIGURATION: Unable to retrieve")
  end

  defp report_tenant_pool_settings do
    # Get tenants with active traffic (outbound pools)
    active_tenant_ids = get_active_tenant_ids()

    # Get cached settings only for active tenants
    tenant_settings =
      get_all_cached_tenant_settings()
      |> Enum.filter(fn {tenant_id, _} -> tenant_id in active_tenant_ids end)

    global_defaults = PoolStats.get_outbound_config()

    if tenant_settings != [] do
      Enum.each(tenant_settings, fn {tenant_id, settings} ->
        # Get tenant name if available
        tenant_name = get_tenant_name(tenant_id)

        IO.puts("  Tenant: #{tenant_name} (#{String.slice(tenant_id, 0, 8)}...)")

        # Get effective pool config (with fallbacks to defaults)
        pool_config = AlterneraProxy.Settings.get_pool_config(tenant_id)

        IO.puts("    Outbound HTTP/1.1:")

        pool_size = pool_config.streaming_h1_pool_size
        pool_size_indicator = if settings[:streaming_h1_pool_size], do: "", else: " (default)"
        IO.puts("      pool_size: #{pool_size}#{pool_size_indicator} (forward door)")

        # A reverse site's own upstream has a pool of the site's, sized by
        # its `upstream_pool_size`; the run's site may be gone by now.
        IO.puts(
          "      reverse site pool_size: " <>
            "#{SettingsDefaults.reverse_site_upstream_pool_size()} " <>
            "(default, per site, unless the site sets upstream_pool_size)"
        )

        idle_timeout = pool_config.http1_idle_timeout_ms
        idle_indicator = if settings[:http1_idle_timeout_ms], do: "", else: " (default)"
        IO.puts("      idle_timeout: #{idle_timeout}ms#{idle_indicator}")

        pool_timeout = pool_config.http1_pool_timeout_ms
        pool_timeout_indicator = if settings[:http1_pool_timeout_ms], do: "", else: " (default)"
        IO.puts("      pool_timeout: #{pool_timeout}ms#{pool_timeout_indicator}")

        IO.puts("    Outbound HTTP/2:")

        IO.puts(
          "      max_concurrent_streams_fallback: #{global_defaults.http2_max_concurrent_streams_fallback}"
        )

        max_conns = pool_config.http2_max_connections_per_host

        max_conns_indicator =
          if settings[:http2_max_connections_per_host], do: "", else: " (default)"

        IO.puts("      max_connections_per_host: #{max_conns}#{max_conns_indicator}")

        busy_threshold = pool_config.http2_busy_threshold
        busy_indicator = if settings[:http2_busy_threshold], do: "", else: " (default)"
        IO.puts("      busy_threshold: #{busy_threshold}#{busy_indicator}")

        IO.puts("    Shared:")

        read_timeout = pool_config.read_timeout_ms
        read_indicator = if settings[:read_timeout_ms], do: "", else: " (default)"
        IO.puts("      read_timeout: #{read_timeout}ms#{read_indicator}")

        # Also show protocol and rate limit settings
        protocol_pref = Map.get(settings, :outbound_protocol_preference, :http1)
        inbound_pref = Map.get(settings, :inbound_protocol_preference, :http1)
        rate_limit_enabled = Map.get(settings, :rate_limit_enabled, false)

        rate_limit_str =
          if rate_limit_enabled do
            limits = format_rate_limits(settings)
            "rate_limit=#{limits}"
          else
            "rate_limit=off"
          end

        IO.puts(
          "    Protocol: outbound=#{protocol_pref}, inbound=#{inbound_pref}, #{rate_limit_str}"
        )
      end)
    else
      # No active tenants - show global defaults
      IO.puts("  No active tenants - showing global defaults:")
      IO.puts("  Outbound HTTP/1.1:")
      IO.puts("    pool_size: #{global_defaults.streaming_h1_pool_size}")
      IO.puts("    idle_timeout: #{global_defaults.http1_idle_timeout_ms}ms")
      IO.puts("    pool_timeout: #{global_defaults.http1_pool_timeout_ms}ms")
      IO.puts("  Outbound HTTP/2:")

      IO.puts(
        "    max_concurrent_streams_fallback: #{global_defaults.http2_max_concurrent_streams_fallback}"
      )

      IO.puts("    max_connections_per_host: #{global_defaults.http2_max_connections_per_host}")
      IO.puts("    busy_threshold: #{global_defaults.http2_busy_threshold}")
      IO.puts("  Shared:")
      IO.puts("    read_timeout: #{global_defaults.read_timeout_ms}ms")
    end
  rescue
    _ ->
      IO.puts("  Tenant Pool Settings: Unable to retrieve")
  end

  defp get_tenant_name(tenant_id) do
    case Ash.get(AlterneraProxy.Accounts.Tenant, tenant_id,
           actor: AlterneraProxy.SystemActor.new()
         ) do
      {:ok, tenant} -> tenant.name
      _ -> "Unknown"
    end
  rescue
    _ -> "Unknown"
  end

  defp format_rate_limits(settings) do
    limits = []

    limits =
      if settings[:rate_limit_http_per_second],
        do: limits ++ ["#{settings[:rate_limit_http_per_second]}/s"],
        else: limits

    limits =
      if settings[:rate_limit_http_per_minute],
        do: limits ++ ["#{settings[:rate_limit_http_per_minute]}/m"],
        else: limits

    limits =
      if settings[:rate_limit_http_per_hour],
        do: limits ++ ["#{settings[:rate_limit_http_per_hour]}/h"],
        else: limits

    limits =
      if settings[:rate_limit_http_per_day],
        do: limits ++ ["#{settings[:rate_limit_http_per_day]}/d"],
        else: limits

    if limits == [], do: "on", else: Enum.join(limits, ",")
  end

  defp get_all_cached_tenant_settings do
    # Query ETS for all {:settings, tenant_id} entries
    :ets.match_object(:settings_cache_ets, {{:settings, :_}, :_})
    |> Enum.map(fn {{:settings, tenant_id}, settings} -> {tenant_id, settings} end)
  rescue
    _ -> []
  end

  defp get_active_tenant_ids do
    # Get unique tenant IDs from active outbound pools
    pool_stats = PoolStats.get_stats()

    pool_stats.pools
    |> Enum.map(& &1.tenant_id)
    |> Enum.uniq()
  rescue
    _ -> []
  end

  defp report_queue_pressure_inline(analysis) when map_size(analysis) == 0 do
    IO.puts("  No queue samples collected")
  end

  defp report_queue_pressure_inline(analysis) do
    IO.puts("  Samples: #{analysis.sample_count} over #{analysis.duration_ms}ms")

    total = analysis.total

    if total.max > 0 or analysis.outbound_http2_streams.max > 0 do
      IO.puts(
        "  Total queue: max=#{total.max}, avg=#{Float.round(total.avg, 1)}, p95=#{total.p95}"
      )

      IO.puts("  Samples with queuing: #{total.non_zero_count}/#{analysis.sample_count}")

      # Show breakdown
      breakdown = []

      breakdown =
        if analysis.db_main.max > 0,
          do: breakdown ++ ["db_main(#{analysis.db_main.max})"],
          else: breakdown

      breakdown =
        if analysis.db_traffic.max > 0,
          do: breakdown ++ ["db_traffic(#{analysis.db_traffic.max})"],
          else: breakdown

      breakdown =
        if analysis.inbound.max > 0,
          do: breakdown ++ ["inbound(#{analysis.inbound.max})"],
          else: breakdown

      breakdown =
        if analysis.outbound_http1.max > 0,
          do: breakdown ++ ["http1(#{analysis.outbound_http1.max})"],
          else: breakdown

      breakdown =
        if analysis.outbound_http2_msg_queue.max > 0,
          do: breakdown ++ ["http2_queue(#{analysis.outbound_http2_msg_queue.max})"],
          else: breakdown

      if breakdown != [] do
        IO.puts("  Breakdown: #{Enum.join(breakdown, ", ")}")
      end

      # HTTP/2 streams (separate line - shows in-flight requests, not queuing)
      if analysis.outbound_http2_streams.max > 0 do
        streams = analysis.outbound_http2_streams
        max_per_pool = analysis.outbound_http2_max_streams

        IO.puts(
          "  HTTP/2 streams: total_max=#{streams.max}, avg=#{Float.round(streams.avg, 1)}, max_per_pool=#{max_per_pool.max}"
        )
      end
    else
      IO.puts("  No queuing detected during sampling period")
    end
  end

  # ------------------------------------------------------------------
  # Queue Sampling Functions
  # ------------------------------------------------------------------

  defp capture_queue_snapshot do
    {http1_queue, http2} = get_outbound_queues_by_protocol()

    %{
      db_main: get_db_queue(:main),
      db_traffic: get_db_queue(:traffic),
      inbound: get_inbound_queue(),
      outbound_http1: http1_queue,
      outbound_http2_msg_queue: http2.msg_queue,
      outbound_http2_streams: http2.active_streams,
      outbound_http2_max_streams: http2.max_streams_per_pool
    }
  end

  defp get_db_queue(repo_name) do
    repo =
      case repo_name do
        :main -> AlterneraProxy.Repo
        :traffic -> AlterneraProxy.TrafficRepo
      end

    try do
      [{_, pool_pid, _, _}] = Supervisor.which_children(repo)
      metrics = DBConnection.get_connection_metrics(pool_pid)

      Enum.reduce(metrics, 0, fn m, acc ->
        acc + Map.get(m, :checkout_queue_length, 0)
      end)
    rescue
      _ -> 0
    end
  end

  defp get_inbound_queue do
    workers = AcceptWorkerSupervisor.worker_info()

    workers
    |> Enum.filter(&(&1.status == :running))
    |> Enum.map(& &1.message_queue_len)
    |> Enum.sum()
  catch
    # Handle exit from GenServer.call when AcceptWorkerSupervisor isn't started yet
    :exit, _ -> 0
  end

  defp get_outbound_queues_by_protocol do
    pool_stats = PoolStats.get_stats()

    {http1_pools, http2_pools} = Enum.split_with(pool_stats.pools, &(&1.protocol == :http1))

    # HTTP/1.1: just message queue (NimblePool)
    http1_queue =
      http1_pools
      |> Enum.map(fn pool ->
        case pool_pid(pool.pool_name) do
          nil -> 0
          pid -> elem(Process.info(pid, :message_queue_len), 1)
        end
      end)
      |> Enum.sum()

    # HTTP/2: message queue + active streams (gen_statem)
    http2_details =
      http2_pools
      |> Enum.map(fn pool ->
        case pool_pid(pool.pool_name) do
          nil ->
            %{msg_queue: 0, active_streams: 0}

          pid ->
            msg_queue = elem(Process.info(pid, :message_queue_len), 1)

            active_streams =
              try do
                {_state_name, state_data} = :sys.get_state(pid, 100)
                map_size(state_data.requests)
              catch
                # Handle both exits (like timeout) and exceptions
                :exit, _ -> 0
                _, _ -> 0
              end

            %{msg_queue: msg_queue, active_streams: active_streams}
        end
      end)

    http2 = %{
      msg_queue: Enum.sum(Enum.map(http2_details, & &1.msg_queue)),
      active_streams: Enum.sum(Enum.map(http2_details, & &1.active_streams)),
      max_streams_per_pool: Enum.max(Enum.map(http2_details, & &1.active_streams), fn -> 0 end)
    }

    {http1_queue, http2}
  rescue
    _ -> {0, %{msg_queue: 0, active_streams: 0, max_streams_per_pool: 0}}
  end

  defp analyze_queue_samples([]), do: %{}

  defp analyze_queue_samples(samples) do
    db_main_queues = Enum.map(samples, fn {_, s} -> s.db_main end)
    db_traffic_queues = Enum.map(samples, fn {_, s} -> s.db_traffic end)
    inbound_queues = Enum.map(samples, fn {_, s} -> s.inbound end)

    # HTTP/1.1 outbound
    http1_queues = Enum.map(samples, fn {_, s} -> s.outbound_http1 end)

    # HTTP/2 outbound: message queue (callers waiting)
    http2_msg_queues = Enum.map(samples, fn {_, s} -> s.outbound_http2_msg_queue end)

    # HTTP/2 outbound: active streams (in-flight requests)
    http2_streams = Enum.map(samples, fn {_, s} -> s.outbound_http2_streams end)

    # HTTP/2 max streams per pool
    http2_max_streams = Enum.map(samples, fn {_, s} -> s.outbound_http2_max_streams end)

    # Total pressure: queues + active streams
    total_queues =
      Enum.map(samples, fn {_, s} ->
        s.db_main + s.db_traffic + s.inbound + s.outbound_http1 + s.outbound_http2_msg_queue
      end)

    %{
      sample_count: length(samples),
      duration_ms: calculate_sample_duration(samples),
      db_main: compute_queue_stats(db_main_queues),
      db_traffic: compute_queue_stats(db_traffic_queues),
      inbound: compute_queue_stats(inbound_queues),
      outbound_http1: compute_queue_stats(http1_queues),
      outbound_http2_msg_queue: compute_queue_stats(http2_msg_queues),
      outbound_http2_streams: compute_queue_stats(http2_streams),
      outbound_http2_max_streams: compute_queue_stats(http2_max_streams),
      total: compute_queue_stats(total_queues)
    }
  end

  defp calculate_sample_duration([_single]), do: 0

  defp calculate_sample_duration(samples) do
    timestamps = Enum.map(samples, fn {ts, _} -> ts end)
    Enum.max(timestamps) - Enum.min(timestamps)
  end

  defp compute_queue_stats([]), do: %{min: 0, max: 0, avg: 0.0, p95: 0, sum: 0}

  defp compute_queue_stats(values) do
    sorted = Enum.sort(values)
    count = length(sorted)
    sum = Enum.sum(sorted)

    %{
      min: List.first(sorted),
      max: List.last(sorted),
      avg: sum / count,
      p95: Enum.at(sorted, round(count * 0.95) - 1) || List.last(sorted),
      sum: sum,
      # Count of samples where queue > 0
      non_zero_count: Enum.count(values, &(&1 > 0))
    }
  end

  defp print_queue_pressure_report(samples, analysis) do
    IO.puts("\n" <> String.duplicate("=", 70))
    IO.puts("  QUEUE PRESSURE ANALYSIS")
    IO.puts(String.duplicate("=", 70))

    IO.puts("\n  Sampling: #{analysis.sample_count} samples over #{analysis.duration_ms}ms")
    IO.puts("  " <> String.duplicate("-", 40))

    # Print per-pool stats
    print_pool_queue_stats("Database (main)", analysis.db_main)
    print_pool_queue_stats("Database (traffic)", analysis.db_traffic)
    print_pool_queue_stats("Inbound (client connections)", analysis.inbound)
    print_pool_queue_stats("Outbound pools", analysis.outbound)

    IO.puts("\n  TOTAL QUEUE PRESSURE")
    IO.puts("  " <> String.duplicate("-", 40))
    print_pool_queue_stats("Combined", analysis.total)

    # Print queue timeline summary (show when queuing occurred)
    print_queue_timeline_summary(samples)

    IO.puts(String.duplicate("=", 70) <> "\n")
  end

  defp print_pool_queue_stats(name, stats) do
    if stats.max > 0 do
      IO.puts("  #{name}:")

      IO.puts(
        "    min=#{stats.min}, max=#{stats.max}, avg=#{Float.round(stats.avg, 1)}, p95=#{stats.p95}"
      )

      IO.puts("    samples with queue > 0: #{stats.non_zero_count}")
    else
      IO.puts("  #{name}: No queuing detected")
    end
  end

  defp print_queue_timeline_summary([]), do: :ok
  defp print_queue_timeline_summary([_]), do: :ok

  defp print_queue_timeline_summary(samples) do
    # Find periods of high queuing (total > 5)
    high_queue_periods =
      samples
      |> Enum.filter(fn {_, s} ->
        s.db_main + s.db_traffic + s.inbound + s.outbound > 5
      end)

    if high_queue_periods != [] do
      IO.puts("\n  HIGH QUEUE PERIODS (total > 5)")
      IO.puts("  " <> String.duplicate("-", 40))

      # Get the earliest timestamp as reference
      first_ts = samples |> Enum.map(fn {ts, _} -> ts end) |> Enum.min()

      high_queue_periods
      |> Enum.sort_by(fn {ts, _} -> ts end)
      |> Enum.take(10)
      |> Enum.each(fn {ts, s} ->
        relative_ms = ts - first_ts
        total = s.db_main + s.db_traffic + s.inbound + s.outbound

        IO.puts(
          "    +#{relative_ms}ms: total=#{total} " <>
            "(db:#{s.db_main + s.db_traffic}, in:#{s.inbound}, out:#{s.outbound})"
        )
      end)

      if length(high_queue_periods) > 10 do
        IO.puts("    ... and #{length(high_queue_periods) - 10} more periods")
      end
    end
  end
end
