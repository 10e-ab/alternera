defmodule ReactiveProxy.Telemetry.LegacyDispatchMonitor do
  @moduledoc """
  Soak counter for the legacy parse-reserialize forwarding routes.

  Stage 2 of `docs/LEGACY_CODE_REMOVAL_PLAN.md` gates deletion of the legacy
  forwarding path on a telemetry soak proving the remaining fallback routes
  trend to ~0 under real traffic. The proxy already *emits* the two relevant
  events, but nothing persisted them — they fired into the void. This GenServer
  is the always-on capture sink: it owns an ETS table and accumulates per-reason
  counts so the soak can be read at any time.

  Captured events:

    * `[:reactive_proxy, :streaming, :legacy_dispatch]` — the `:continue` routes
      that bypass the Forwarder and drop into legacy forwarding, split by
      `reason` (`:auth_undetermined`, `:auth_undetermined_incomplete`,
      `:path_selector_legacy`) and `transport` (`:tcp` / `:tls`).
    * `[:reactive_proxy, :streaming, :connection, :stop]` — every streaming
      connection close, bucketed by `reason`. The `:fallback` bucket is the
      Route-1 test-id legacy handoff we are gating on; the other buckets
      (`:normal` / `:error` / `:unknown`) form the denominator so "~0" is
      interpretable as a fraction of total traffic.
    * `[:reactive_proxy, :path_selector, :decision]` — only the `:legacy`
      decisions are counted, by precise sub-reason (`:h2c_upgrade_deferred` /
      `:protocol_mismatch`). This is the deliberate PathSelector fallback that
      Stage 2 must migrate or refuse before Group A can be deleted; the coarse
      `:path_selector_legacy` bucket in `legacy_dispatch` is its `:continue`-site
      twin.

  The ETS table is owned by this GenServer (so it survives proxy-worker churn)
  but resets on process/VM restart; `since` records when counting began so a
  rate can be derived.

  ## Reading the soak

      :rpc.call(:"reactive_proxy@127.0.0.1",
        ReactiveProxy.Telemetry.LegacyDispatchMonitor, :stats, [])

  ## Resetting before a run

      :rpc.call(:"reactive_proxy@127.0.0.1",
        ReactiveProxy.Telemetry.LegacyDispatchMonitor, :reset, [])
  """

  use GenServer

  require Logger

  @table :legacy_dispatch_soak
  @handler_id "legacy-dispatch-soak"

  @events [
    [:reactive_proxy, :streaming, :legacy_dispatch],
    [:reactive_proxy, :streaming, :connection, :stop],
    [:reactive_proxy, :path_selector, :decision]
  ]

  ## Lifecycle ----------------------------------------------------------------

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    # Owned by this process so the counters survive transient proxy workers.
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    :ets.insert(@table, {:since, System.system_time(:millisecond)})
    attach_handlers()
    {:ok, %{}}
  end

  @impl true
  def terminate(_reason, _state) do
    detach_handlers()
    :ok
  end

  ## Telemetry ----------------------------------------------------------------

  @doc """
  Attach the soak handlers. Called from `init/1`; idempotent, so a duplicate
  attach (e.g. a handler left over from a previous incarnation) is ignored.
  """
  @spec attach_handlers() :: :ok
  def attach_handlers do
    case :telemetry.attach_many(@handler_id, @events, &__MODULE__.handle_event/4, nil) do
      :ok ->
        Logger.info("[LegacyDispatchMonitor] soak counters attached")
        :ok

      {:error, :already_exists} ->
        :ok
    end
  end

  @doc "Detach the soak handlers."
  @spec detach_handlers() :: :ok | {:error, :not_found}
  def detach_handlers do
    :telemetry.detach(@handler_id)
  end

  @doc false
  def handle_event(
        [:reactive_proxy, :streaming, :legacy_dispatch],
        _measurements,
        metadata,
        _config
      ) do
    reason = metadata[:reason] || :unknown
    transport = metadata[:transport] || :unknown
    bump({:legacy_dispatch, reason, transport})
  rescue
    error ->
      Logger.error("[LegacyDispatchMonitor] legacy_dispatch handler error: #{inspect(error)}")
  end

  def handle_event(
        [:reactive_proxy, :streaming, :connection, :stop],
        _measurements,
        metadata,
        _config
      ) do
    reason = metadata[:reason] || :unknown
    bump({:connection_stop, reason})
  rescue
    error ->
      Logger.error("[LegacyDispatchMonitor] connection_stop handler error: #{inspect(error)}")
  end

  def handle_event(
        [:reactive_proxy, :path_selector, :decision],
        _measurements,
        %{decision: :legacy} = metadata,
        _config
      ) do
    # Only legacy decisions matter for the gate; the precise sub-reason
    # (:h2c_upgrade_deferred vs :protocol_mismatch) tells Stage 2 which
    # capability still depends on the legacy forwarder. Streaming decisions
    # short-circuit at the function head below.
    reason = metadata[:reason] || :unknown
    bump({:path_selector_legacy, reason})
  rescue
    error ->
      Logger.error("[LegacyDispatchMonitor] path_selector handler error: #{inspect(error)}")
  end

  def handle_event(_event, _measurements, _metadata, _config), do: :ok

  ## Reads --------------------------------------------------------------------

  @doc """
  Return accumulated soak counts since counting began.

      %{
        since: ~U[...],
        uptime_seconds: 1234,
        legacy_dispatch: %{{:auth_undetermined, :tcp} => 0, ...},
        legacy_dispatch_total: 0,
        connection_stop: %{normal: 9001, fallback: 0, error: 2},
        connection_stop_total: 9003,
        fallback_count: 0,
        gate_clear?: true
      }

  `gate_clear?` is the Stage 2 precondition: both the `:continue`-legacy
  dispatch total and the Route-1 `:fallback` count are zero.
  """
  @spec stats() :: map()
  def stats do
    rows = safe_tab2list()

    since_ms =
      Enum.find_value(rows, fn
        {:since, ms} -> ms
        _ -> nil
      end)

    legacy =
      for {{:legacy_dispatch, reason, transport}, count} <- rows, into: %{} do
        {{reason, transport}, count}
      end

    stops =
      for {{:connection_stop, reason}, count} <- rows, into: %{} do
        {reason, count}
      end

    path_selector_legacy =
      for {{:path_selector_legacy, reason}, count} <- rows, into: %{} do
        {reason, count}
      end

    legacy_total = legacy |> Map.values() |> Enum.sum()
    fallback_count = Map.get(stops, :fallback, 0)
    now_ms = System.system_time(:millisecond)

    %{
      since: since_ms && DateTime.from_unix!(since_ms, :millisecond),
      uptime_seconds: since_ms && div(now_ms - since_ms, 1000),
      legacy_dispatch: legacy,
      legacy_dispatch_total: legacy_total,
      path_selector_legacy: path_selector_legacy,
      connection_stop: stops,
      connection_stop_total: stops |> Map.values() |> Enum.sum(),
      fallback_count: fallback_count,
      gate_clear?: legacy_total == 0 and fallback_count == 0
    }
  end

  @doc "Reset all counters and restart the soak window."
  @spec reset() :: :ok
  def reset do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      _ref ->
        :ets.delete_all_objects(@table)
        :ets.insert(@table, {:since, System.system_time(:millisecond)})
        :ok
    end
  end

  ## Internal -----------------------------------------------------------------

  defp bump(key) do
    :ets.update_counter(@table, key, {2, 1}, {key, 0})
    :ok
  rescue
    # Table not yet created (handler fired before init/1) — drop the sample.
    ArgumentError -> :ok
  end

  defp safe_tab2list do
    case :ets.whereis(@table) do
      :undefined -> []
      _ref -> :ets.tab2list(@table)
    end
  end
end
