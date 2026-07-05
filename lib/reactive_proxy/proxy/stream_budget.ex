defmodule ReactiveProxy.Proxy.StreamBudget do
  @moduledoc """
  Per-tenant concurrency budget for inbound connections.

  Limits the total number of concurrent in-flight upstream requests across all
  connections for a given tenant. HTTP/2 inbound claims one slot per stream
  (`H2HolderCodec`); HTTP/1.1 inbound claims one slot per in-flight upstream
  request (`H1PoolForwarder`), since H1 is one-request-at-a-time per connection.
  The budget therefore spans both protocols — a tenant can't sidestep its H2
  stream cap by switching to H1.

  The AIMD adaptation below (SETTINGS broadcast, timeout/pressure reports) is
  HTTP/2-only: it informs H2 clients of a reduced `max_concurrent_streams` via
  Registry dispatch. H1 connections consume and release slots against the shared
  budget but do not participate in AIMD feedback (there is no equivalent
  in-band throttle signal on HTTP/1.1).

  Uses AIMD (Additive Increase, Multiplicative Decrease) to adapt the H2 budget
  based on observed performance:

  - **Additive increase**: Every tick, if utilization < 80%, recover by step (up to initial)
  - **Multiplicative decrease**: On timeout report, halve the budget (floor at min)

  When the budget changes, proactively sends SETTINGS frames to all HTTP/2
  connections for the tenant via Registry dispatch, reducing their
  `max_concurrent_streams` so clients are properly informed.

  Uses ETS for fast lock-free claim/release from any process.

  **Crash recovery**: If this GenServer restarts, ETS tables are recreated
  empty. In-flight streams that claimed a budget slot will release into
  the new (empty) tables — `decrement_count` floors at 0, so this is
  harmless. New `claim_stream` calls restart from budget = `initial`,
  allowing a brief over-admission window (one tick period) until the
  tick handler rebuilds tenant state from active connections.
  """

  use GenServer
  require Logger

  @stream_counts_table :stream_budget_counts
  @stream_config_table :stream_budget_config
  # Global warn-rate limiter: one log per second per tenant across all handler processes.
  # Key: {tenant_id, second_bucket}, value: true. Stale entries pruned each tick.
  @warn_rate_table :stream_budget_warn_rate

  # Defaults (overridable via config)
  #
  # Fallback used only when :stream_budget_initial is absent from Application config.
  # The authoritative value lives in config/config.exs under :proxy_defaults.
  @default_initial 10_000
  @default_min 100
  @default_min_per_connection 2
  @default_increase_step 50
  @default_tick_ms 2_000
  @default_utilization_threshold 0.8

  # persistent_term keys for stable startup values cached at init time
  @initial_term_key {__MODULE__, :initial}
  @min_per_conn_term_key {__MODULE__, :min_per_connection}

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Returns the initial budget value cached at GenServer startup."
  def initial_budget, do: :persistent_term.get(@initial_term_key, @default_initial)

  @doc "Returns the minimum per-connection budget cached at GenServer startup."
  def min_per_connection,
    do: :persistent_term.get(@min_per_conn_term_key, @default_min_per_connection)

  @doc "Returns the current stream budget configuration by reading application env."
  def get_config, do: load_config()

  @doc """
  Claim a stream slot for a tenant. Returns :ok or {:error, :budget_exhausted}.
  Called from `H2HolderCodec` when a new HEADERS frame opens a stream, and from
  `H1PoolForwarder` before contacting upstream for an in-flight H1 request.

  When tenant_id is nil (pre-auth h2c / IP-auth miss), always allows (budget not
  enforced).
  """
  @spec claim_stream(String.t() | nil) :: :ok | {:error, :budget_exhausted}
  def claim_stream(nil), do: :ok

  def claim_stream(tenant_id) when is_binary(tenant_id) do
    budget = get_budget_limit(tenant_id)

    # Atomically increment first, then check — avoids TOCTOU race where multiple
    # concurrent processes all read the same count, all pass the budget check, and
    # all increment, overshooting the limit. If we exceed the budget after incrementing
    # we roll back immediately.
    #
    # Note: there is a separate, smaller budget TOCTOU — if AIMD halves the budget
    # between this read and the increment below, this claim may be approved against
    # the old (pre-decrease) limit. This one-generation lag is acceptable; the next
    # claim enforces the updated budget.
    new_count = increment_count(tenant_id)

    if new_count > budget do
      decrement_count(tenant_id)

      # Global rate-limit: one warning per second per tenant across all handler processes.
      # Uses a second-bucket key so only the first process to hit this in any given second
      # logs — regardless of how many concurrent Http2Handler processes are running.
      bucket = div(System.monotonic_time(:millisecond), 1_000)

      if table_exists?(@warn_rate_table) and
           :ets.insert_new(@warn_rate_table, {{tenant_id, bucket}, true}) do
        Logger.warning(
          "[StreamBudget] Budget exhausted for tenant #{String.slice(tenant_id, 0, 8)}...: #{new_count - 1}/#{budget}"
        )
      end

      :telemetry.execute(
        [:reactive_proxy, :stream_budget, :exhausted],
        %{count: 1},
        %{tenant_id: tenant_id, active: new_count - 1, budget: budget}
      )

      {:error, :budget_exhausted}
    else
      :ok
    end
  end

  @doc """
  Release a stream slot for a tenant.
  Called from `H2HolderCodec` when a stream completes or is reset, and from
  `H1PoolForwarder` when an in-flight H1 request completes (success, failure, or
  crash).
  """
  @spec release_stream(String.t() | nil) :: :ok
  def release_stream(nil), do: :ok

  def release_stream(tenant_id) when is_binary(tenant_id) do
    decrement_count(tenant_id)
    :ok
  end

  @doc """
  Get current budget info for a tenant: {active_streams, budget_limit}.
  """
  @spec get_budget(String.t()) :: {non_neg_integer(), non_neg_integer()}
  def get_budget(tenant_id) when is_binary(tenant_id) do
    {get_active_count(tenant_id), get_budget_limit(tenant_id)}
  end

  @doc """
  Report that a stream timed out for a tenant.
  Triggers AIMD multiplicative decrease (halves the budget).

  Debounced with a full tick period cooldown (`tick_ms`, default 2s).
  Uses an independent debounce map from `report_outbound_pressure/1`,
  so both can fire within the same tick window under simultaneous
  timeout + capacity exhaustion. This is intentional — the timeout
  halving (50%) dominates the pressure nudge (20%).
  """
  @spec report_timeout(String.t() | nil) :: :ok
  def report_timeout(nil), do: :ok

  def report_timeout(tenant_id) when is_binary(tenant_id) do
    GenServer.cast(__MODULE__, {:report_timeout, tenant_id})
  catch
    :exit, _ -> :ok
  end

  @doc """
  Report that an outbound pool is approaching capacity (≥80% utilization).

  Triggers a gentle proactive decrease (20%) rather than the aggressive AIMD
  halving used for timeouts. This fires *before* the pool is overwhelmed so
  clients receive a SETTINGS update and naturally reduce their concurrency,
  preventing pool saturation rather than reacting to it.

  Debounced with a half-tick cooldown (`tick_ms / 2`, default 1s).
  Uses an independent debounce map from `report_timeout/1`.
  """
  @spec report_outbound_pressure(String.t() | nil) :: :ok
  def report_outbound_pressure(nil), do: :ok

  def report_outbound_pressure(tenant_id) when is_binary(tenant_id) do
    GenServer.cast(__MODULE__, {:report_outbound_pressure, tenant_id})
  catch
    :exit, _ -> :ok
  end

  @doc """
  Returns an effective timeout based on current budget utilization and budget
  reduction ratio.

  Two axes drive timeout reduction:
  - **Utilization** (active/budget): high stream count relative to budget limit
  - **Budget ratio** (current/initial): AIMD has reduced budget due to recent
    pressure (e.g. pool_recreation_failed fallbacks), even when active count is low

  The budget ratio axis catches the common case where outbound is saturated
  (triggering AIMD decreases) but few streams are concurrently active because
  most are queued or have already timed out.
  """
  @spec get_effective_timeout(String.t() | nil, non_neg_integer()) :: non_neg_integer()
  def get_effective_timeout(nil, base_timeout), do: base_timeout

  def get_effective_timeout(tenant_id, base_timeout) when is_binary(tenant_id) do
    {active, budget} = get_budget(tenant_id)
    utilization = if budget > 0, do: active / budget, else: 0.0
    initial = :persistent_term.get(@initial_term_key, @default_initial)
    budget_ratio = if initial > 0, do: budget / initial, else: 1.0

    # Capped timeouts use min(base_timeout, cap) so they never *increase* the
    # caller's timeout — only shorten it when the system is under pressure.
    # A 5s cap under severe pressure is aggressive but intentional: failing fast
    # frees budget slots for new streams and avoids cascading queue build-up.
    # If this causes excessive false timeouts, raise the cap or tune AIMD recovery.
    cond do
      utilization >= 0.9 -> min(base_timeout, 5_000)
      utilization >= 0.7 -> min(base_timeout, 10_000)
      # Budget has been halved to ≤20% of initial (3+ halvings) — severe pressure
      budget_ratio <= 0.2 -> min(base_timeout, 5_000)
      # Budget has been halved to ≤50% of initial (1+ halvings) — moderate pressure
      budget_ratio <= 0.5 -> min(base_timeout, 10_000)
      true -> base_timeout
    end
  end

  @doc """
  Get stats for all tenants with active streams.
  """
  @spec stats() :: list(map())
  def stats do
    if table_exists?(@stream_counts_table) do
      :ets.tab2list(@stream_counts_table)
      |> Enum.map(fn {tenant_id, active} ->
        %{tenant_id: tenant_id, active: active, budget: get_budget_limit(tenant_id)}
      end)
    else
      []
    end
  rescue
    ArgumentError -> []
  end

  # Server Implementation

  @impl true
  def init(_opts) do
    # ETS tables are :public so that hot-path callers (Http2Handler, H2StreamWriter)
    # in arbitrary processes can read/update counters without routing through this
    # GenServer. Public write is safe because all callers are trusted in-app processes.
    # write_concurrency enables concurrent update_counter from many streams.
    :ets.new(@stream_counts_table, [
      :named_table,
      :set,
      :public,
      {:write_concurrency, true},
      {:read_concurrency, true}
    ])

    :ets.new(@stream_config_table, [
      :named_table,
      :set,
      :public,
      {:write_concurrency, true},
      {:read_concurrency, true}
    ])

    # Global warning rate-limiting across all handler processes
    :ets.new(@warn_rate_table, [
      :named_table,
      :set,
      :public,
      {:write_concurrency, true}
    ])

    config = load_config()
    timer_ref = schedule_tick(config.tick_ms)

    # Cache stable startup values in persistent_term so hot-path functions can read
    # them without calling load_config() (two Application.get_env calls) per request.
    :persistent_term.put(@initial_term_key, config.initial)
    :persistent_term.put(@min_per_conn_term_key, config.min_per_connection)

    Logger.info(
      "[StreamBudget] Started with initial=#{config.initial}, min=#{config.min}, " <>
        "min_per_conn=#{config.min_per_connection}, step=#{config.increase_step}, tick=#{config.tick_ms}ms"
    )

    {:ok,
     %{
       config: config,
       timer_ref: timer_ref,
       last_decrease: %{},
       last_pressure: %{},
       # Tracks last broadcast connection count per tenant to skip redundant
       # steady-state broadcasts when nothing has changed.
       last_connection_counts: %{}
     }}
  end

  @impl true
  def handle_cast({:report_timeout, tenant_id}, state) do
    config = state.config
    now = System.monotonic_time(:millisecond)

    # Debounce: skip if we already decreased this tenant within one tick period.
    # Default to (now - cooldown - 1) so the first call for a new tenant always
    # passes — System.monotonic_time/1 can be negative, making a default of 0
    # incorrectly trigger the cooldown guard on the very first report.
    cooldown_ms = config.tick_ms
    last_time = Map.get(state.last_decrease, tenant_id, now - cooldown_ms - 1)

    if now - last_time < cooldown_ms do
      {:noreply, state}
    else
      current_budget = get_budget_limit(tenant_id)

      # Multiplicative decrease: halve the budget (floor at min)
      new_budget = max(config.min, div(current_budget, 2))

      if new_budget != current_budget do
        set_budget_limit(tenant_id, new_budget)

        Logger.warning(
          "[StreamBudget] Timeout for tenant #{String.slice(tenant_id, 0, 8)}..., " <>
            "budget decreased: #{current_budget} -> #{new_budget}"
        )

        :telemetry.execute(
          [:reactive_proxy, :stream_budget, :decrease],
          %{old_budget: current_budget, new_budget: new_budget},
          %{tenant_id: tenant_id, reason: :timeout}
        )

        broadcast_budget_update(tenant_id, new_budget, config.min_per_connection)
      end

      {:noreply, %{state | last_decrease: Map.put(state.last_decrease, tenant_id, now)}}
    end
  end

  @impl true
  def handle_cast({:report_outbound_pressure, tenant_id}, state) do
    config = state.config
    now = System.monotonic_time(:millisecond)

    # Separate debounce from the timeout decrease — pressure fires more frequently
    # (every request at 80%+ utilization) so use half the tick period as cooldown.
    # Default to (now - cooldown - 1) so first call always passes (see report_timeout).
    cooldown_ms = div(config.tick_ms, 2)
    last_time = Map.get(state.last_pressure, tenant_id, now - cooldown_ms - 1)

    if now - last_time < cooldown_ms do
      {:noreply, state}
    else
      current_budget = get_budget_limit(tenant_id)

      # Gentle 20% reduction — firm enough to signal clients but not so aggressive
      # that it causes a cascade of REFUSED_STREAM errors.
      new_budget = max(config.min, current_budget - div(current_budget, 5))

      if new_budget != current_budget do
        set_budget_limit(tenant_id, new_budget)

        Logger.debug(
          "[StreamBudget] Outbound pressure for tenant #{String.slice(tenant_id, 0, 8)}..., " <>
            "budget nudged down: #{current_budget} -> #{new_budget}"
        )

        :telemetry.execute(
          [:reactive_proxy, :stream_budget, :decrease],
          %{old_budget: current_budget, new_budget: new_budget},
          %{tenant_id: tenant_id, reason: :outbound_pressure}
        )

        broadcast_budget_update(tenant_id, new_budget, config.min_per_connection)
      end

      {:noreply, %{state | last_pressure: Map.put(state.last_pressure, tenant_id, now)}}
    end
  end

  @impl true
  def handle_info(:tick, state) do
    config = state.config

    # Prune stale warn-rate entries (older than 2 seconds) to bound ETS growth.
    # Done before the reduce so it runs unconditionally even if the reduce raises.
    prune_warn_rate_table()

    # For each tenant with an active budget, try additive increase.
    # Use reduce to collect idle tenant_ids so we can prune them from the
    # debounce maps (last_decrease / last_pressure) — otherwise those maps
    # grow unboundedly in multi-tenant deployments with tenant churn.
    {last_decrease, last_pressure, last_conn_counts} =
      if table_exists?(@stream_config_table) do
        :ets.tab2list(@stream_config_table)
        |> Enum.reduce(
          {state.last_decrease, state.last_pressure, state.last_connection_counts},
          fn {tenant_id, current_budget}, {ld, lp, lcc} ->
            active = get_active_count(tenant_id)
            utilization = if current_budget > 0, do: active / current_budget, else: 1.0

            cond do
              # Clean up tenants with no active streams — reset budget to initial for
              # burst protection. If budget had grown via AIMD, we don't want to carry
              # that high ceiling into the next traffic burst.
              # Broadcast initial limit first so keep-alive connections restore their
              # max_concurrent_streams rather than staying throttled at the AIMD-reduced value.
              # TOCTOU: active count may have incremented between the read above and the
              # delete below. If a concurrent claim_stream already incremented the (now-deleted)
              # count, its rollback decrements into a fresh entry floored at 0, and the next
              # get_budget_limit call re-initializes via ensure_budget_initialized. The brief
              # over-admission window lasts at most one tick period. Locking across ETS tables
              # would be worse for the hot path.
              active == 0 ->
                # Only broadcast if the budget was reduced by AIMD — if it's still at
                # initial, connections already have the correct max_concurrent_streams.
                if current_budget < config.initial do
                  broadcast_budget_update(tenant_id, config.initial, config.min_per_connection)
                end

                :ets.delete(@stream_config_table, tenant_id)
                :ets.delete(@stream_counts_table, tenant_id)
                {Map.delete(ld, tenant_id), Map.delete(lp, tenant_id), Map.delete(lcc, tenant_id)}

              # Additive increase: recover toward initial after AIMD decrease.
              # Only grows when budget is below initial.
              utilization < config.utilization_threshold and current_budget < config.initial ->
                new_budget = min(config.initial, current_budget + config.increase_step)
                set_budget_limit(tenant_id, new_budget)

                :telemetry.execute(
                  [:reactive_proxy, :stream_budget, :increase],
                  %{old_budget: current_budget, new_budget: new_budget},
                  %{tenant_id: tenant_id, active: active}
                )

                broadcast_budget_update(tenant_id, new_budget, config.min_per_connection)
                {ld, lp, lcc}

              # Budget healthy (at/above initial). Push each connection its fair
              # share `min(ceiling, budget ÷ connections)` so a low-fanout tenant
              # GROWS from the conservative initial floor
              # (`inbound_http2_initial_max_concurrent_streams`) toward the ceiling,
              # while a high-fanout tenant settles near `budget ÷ connections` and
              # the aggregate stays within budget. Gated on a connection-count
              # change so we don't re-broadcast every tick. This is safe from the
              # mid-burst churn the previous code feared: connections now START low
              # and this only moves them toward their fair share — it never drops a
              # connection down from a high initial mid-burst.
              current_budget >= config.initial ->
                count = connection_count(tenant_id)

                if count > 0 and count != Map.get(lcc, tenant_id) do
                  broadcast_budget_update(tenant_id, current_budget, config.min_per_connection)
                  {ld, lp, Map.put(lcc, tenant_id, count)}
                else
                  {ld, lp, lcc}
                end

              true ->
                {ld, lp, lcc}
            end
          end
        )
      else
        {state.last_decrease, state.last_pressure, state.last_connection_counts}
      end

    timer_ref = schedule_tick(config.tick_ms)

    {:noreply,
     %{
       state
       | timer_ref: timer_ref,
         last_decrease: last_decrease,
         last_pressure: last_pressure,
         last_connection_counts: last_conn_counts
     }}
  rescue
    e ->
      Logger.error(
        "[StreamBudget] Tick error: #{inspect(e)}\n#{Exception.format_stacktrace(__STACKTRACE__)}"
      )

      timer_ref = schedule_tick(state.config.tick_ms)
      {:noreply, %{state | timer_ref: timer_ref}}
  end

  # Private

  defp get_active_count(tenant_id) do
    case :ets.lookup(@stream_counts_table, tenant_id) do
      [{^tenant_id, count}] -> count
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  defp get_budget_limit(tenant_id) do
    case :ets.lookup(@stream_config_table, tenant_id) do
      [{^tenant_id, limit}] -> limit
      [] -> ensure_budget_initialized(tenant_id)
    end
  rescue
    ArgumentError -> :persistent_term.get(@initial_term_key, @default_initial)
  end

  # Initialize budget on first access (lazy)
  defp ensure_budget_initialized(tenant_id) do
    initial = :persistent_term.get(@initial_term_key, @default_initial)
    # insert_new to avoid race if two processes initialize concurrently
    :ets.insert_new(@stream_config_table, {tenant_id, initial})

    case :ets.lookup(@stream_config_table, tenant_id) do
      [{^tenant_id, limit}] -> limit
      [] -> initial
    end
  rescue
    ArgumentError -> :persistent_term.get(@initial_term_key, @default_initial)
  end

  defp set_budget_limit(tenant_id, limit) do
    :ets.insert(@stream_config_table, {tenant_id, limit})
  rescue
    ArgumentError -> :ok
  end

  defp increment_count(tenant_id) do
    :ets.update_counter(@stream_counts_table, tenant_id, {2, 1}, {tenant_id, 0})
  rescue
    ArgumentError -> 0
  end

  defp decrement_count(tenant_id) do
    # 4-arg form: default tuple avoids ArgumentError when key is absent (e.g.
    # table was pruned by tick between claim and release). Floor spec {2,-1,0,0}
    # ensures the counter never goes negative.
    :ets.update_counter(@stream_counts_table, tenant_id, {2, -1, 0, 0}, {tenant_id, 0})
  rescue
    ArgumentError -> 0
  end

  defp table_exists?(table) do
    :ets.whereis(table) != :undefined
  rescue
    _ -> false
  end

  defp prune_warn_rate_table do
    stale_bucket = div(System.monotonic_time(:millisecond), 1_000) - 2

    :ets.select_delete(@warn_rate_table, [
      {{{:_, :"$1"}, :_}, [{:<, :"$1", stale_bucket}], [true]}
    ])
  rescue
    ArgumentError -> :ok
  end

  # Live count of a tenant's HTTP/2 codec connections (the same registry
  # `broadcast_budget_update/3` dispatches to). Drives the fair-share growth
  # broadcast in the tick; `count_match/3` avoids materializing the entry list.
  defp connection_count(tenant_id) do
    Registry.count_match(ReactiveProxy.Http2HandlerRegistry, tenant_id, :_)
  rescue
    _ -> 0
  end

  defp broadcast_budget_update(tenant_id, budget, min_per_connection) do
    # Registry.dispatch runs synchronously in the calling process. Under high tenant
    # counts this blocks tick completion, but send/2 is very cheap (~μs each) so the
    # total cost stays well under one tick period for realistic tenant×connection counts.
    # Compute per_connection inside the dispatch callback so the connection count
    # is taken from the live entry list — avoids a TOCTOU where a separate
    # Registry.lookup count goes stale before dispatch runs.
    Registry.dispatch(ReactiveProxy.Http2HandlerRegistry, tenant_id, fn entries ->
      connections = max(1, length(entries))
      per_connection = max(min_per_connection, div(budget, connections))

      for {pid, _value} <- entries do
        send(pid, {:stream_budget_update, per_connection})
      end

      if entries != [] do
        Logger.debug(
          "[StreamBudget] Broadcast budget update for tenant #{String.slice(tenant_id, 0, 8)}...: " <>
            "budget=#{budget}, connections=#{connections}, per_connection=#{per_connection}"
        )
      end
    end)
  rescue
    e ->
      Logger.error("[StreamBudget] Broadcast error: #{inspect(e)}")
      :ok
  end

  defp schedule_tick(ms) do
    Process.send_after(self(), :tick, ms)
  end

  # Load config following the ConnectionAdmission pattern:
  # Precedence: :proxy (env overrides) → :proxy_defaults (config.exs)
  defp load_config do
    proxy_config = Application.get_env(:reactive_proxy, :proxy, [])
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])

    get = fn key, default ->
      Keyword.get(proxy_config, key, Keyword.get(proxy_defaults, key, default))
    end

    %{
      initial: get.(:stream_budget_initial, @default_initial),
      min: get.(:stream_budget_min, @default_min),
      min_per_connection: get.(:stream_budget_min_per_connection, @default_min_per_connection),
      increase_step: get.(:stream_budget_increase_step, @default_increase_step),
      tick_ms: get.(:stream_budget_tick_ms, @default_tick_ms),
      utilization_threshold:
        get.(:stream_budget_utilization_threshold, @default_utilization_threshold)
    }
  end
end
