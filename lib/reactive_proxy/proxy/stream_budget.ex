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

  - **Additive increase**: Every tick with no recent decrease, probe upward by 10%
    of the remaining deficit (floored at the configured step, up to initial) —
    TCP-style: growth is gated on the absence of a loss signal, never on low
    utilization, so a saturated tenant can still recover
  - **Multiplicative decrease**: On timeout report, halve the budget (floor at min)

  When the budget changes, proactively sends SETTINGS frames to all HTTP/2
  connections for the tenant via Registry dispatch, reducing their
  `max_concurrent_streams` so clients are properly informed.

  Uses ETS for fast lock-free claim/release from any process.

  **Claimant janitor**: every claim is also counted per claiming PID
  (`@claimant_table`), and this GenServer monitors each claimant. When a
  claimant dies with claims outstanding — e.g. `ConnectionTracker.cleanup_stale/0`
  hard-kills a non-trapping H1 handler mid-request, so `claim_and_forward`'s
  `after` never runs — the `:DOWN` handler releases the dead PID's outstanding
  claims back to the tenant count. Without this, each such kill leaked one
  slot permanently (the idle-tenant reset only fires at active == 0; measured
  128 orphaned slots over 2 days on 2026-07-25). Invariant this relies on:
  `release_stream/1` is called from the same process that claimed (true for
  `H2HolderCodec` and `H1PoolForwarder`, which claim and release in the
  connection-handler process) — a release from a different PID would skew the
  per-PID ledger and make the janitor over-release on death.

  **Crash recovery**: If this GenServer restarts, ETS tables are recreated
  empty (including the claimant ledger — monitors are lost together with it,
  so the ledger and counts stay consistent). In-flight streams that claimed a
  budget slot will release into the new (empty) tables — `decrement_count`
  floors at 0, so this is harmless. New `claim_stream` calls restart from
  budget = `initial`, allowing a brief over-admission window (one tick period)
  until the tick handler rebuilds tenant state from active connections.
  """

  use GenServer
  require Logger

  @stream_counts_table :stream_budget_counts
  @stream_config_table :stream_budget_config
  # Global warn-rate limiter: one log per second per tenant across all handler processes.
  # Key: {tenant_id, second_bucket}, value: true. Stale entries pruned each tick.
  @warn_rate_table :stream_budget_warn_rate
  # Post-decrease grace: {tenant_id, grace_budget, expiry_mono_ms}. After an AIMD
  # decrease, claims are still allowed up to the PRE-decrease budget, because
  # clients legitimately act on the limit they were last told (RFC 7540 §6.5.2:
  # let existing demand complete when reducing MAX_CONCURRENT_STREAMS). Without
  # this, every decrease refuses streams that were within the advertised limit
  # when the client sent them. The expiry is a liveness backstop, not the real
  # boundary: the tick keeps EXTENDING it while the tenant's active count is
  # still above the current budget (demand draining down is the compliance
  # condition, and drain time is workload-dependent), and deletes the entry as
  # soon as demand fits the budget.
  @stream_grace_table :stream_budget_grace
  # Per-claimant outstanding-claim ledger: {{pid, tenant_id}, count}. Fed by
  # claim_stream/release_stream on the hot path (one update_counter each);
  # consumed by the :DOWN janitor to release claims a dead process never
  # returned. Entries are deleted when their pid dies; a live pid's entry may
  # idle at 0 between requests, which is fine (bounded by live-claimant count).
  # ordered_set, NOT set: tuple keys sort pid-first, so the janitor's
  # per-pid `match_object` walks only that pid's contiguous key range
  # instead of full-scanning the table on every claimant death.
  @claimant_table :stream_budget_claimants
  # Pids the GenServer already monitors: {pid}. Written only by the
  # GenServer (monitor setup / :DOWN); read by `track_claim/1` so the
  # monitor-me cast fires once per claimant lifetime, not on every
  # 0→1 outstanding-claims transition (H1 keep-alive traffic crosses
  # that edge once per request — per-request casts would serialize
  # through this GenServer under load for no benefit).
  @monitored_table :stream_budget_monitored
  # Recent per-tenant connection-count peaks: {tenant_id, peak, seen_mono_ms}.
  # Divisor guard for the fair-share advertisement during connection churn —
  # see churn_peak_connections/2.
  @conn_peak_table :stream_budget_conn_peaks
  # How long a connection-count peak keeps inflating the fair-share divisor
  # after the count drops. Long enough to cover a draining connection
  # generation (codecs unregister only when their last stream drains),
  # short enough that a tenant scaling DOWN recovers full shares promptly.
  @conn_peak_decay_ms 30_000

  # Defaults (overridable via config)
  #
  # Fallback used only when :stream_budget_initial is absent from Application config.
  # The authoritative value lives in config/config.exs under :proxy_defaults.
  @default_initial 10_000
  @default_min 100
  @default_min_per_connection 2
  @default_increase_step 50
  @default_tick_ms 2_000
  # Fair-share rebroadcast period, in ticks: even when the connection count is
  # unchanged, re-push the per-connection share this often so replacement
  # connections (one joined as another left — count identical) get their fair
  # share instead of staying at the conservative initial advertisement.
  @rebroadcast_ticks 5

  # persistent_term keys for stable startup values cached at init time
  @initial_term_key {__MODULE__, :initial}
  @min_per_conn_term_key {__MODULE__, :min_per_connection}
  # Since-boot cumulative count of janitor-reclaimed claims (a :counters ref;
  # created once and kept in persistent_term so it survives GenServer
  # restarts — unlike the per-flush telemetry counter in PerformanceMetrics,
  # this is the monitor UI's stable "has anything ever leaked" signal).
  @reclaimed_counter_key {__MODULE__, :reclaimed_counter}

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
  Since-boot cumulative count of claims the janitor reclaimed from dead
  claimants. Nonzero means something killed connection handlers while they
  held budget slots — surfaced on the monitor's Stream Budget card.
  """
  @spec total_reclaimed() :: non_neg_integer()
  def total_reclaimed do
    case :persistent_term.get(@reclaimed_counter_key, nil) do
      nil -> 0
      ref -> :counters.get(ref, 1)
    end
  end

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

    # Ledger BEFORE the tenant count: once the claimant entry exists, a death
    # at any later point is reclaimed by the :DOWN janitor. The reverse order
    # would leave a death between the two increments as a permanent leak; this
    # order's worst case (death between ledger and count) is a one-slot
    # UNDER-count, which the 0-floor on release clears once the tenant drains.
    track_claim(tenant_id)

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

    # Refusal requires exceeding BOTH the budget and the promise sum (plus no
    # grace): a compliant client may legitimately hold up to the aggregate
    # `max_concurrent_streams` we have ADVERTISED across the tenant's live
    # connections, and that sum transiently exceeds the budget during
    # connection churn (a draining generation's promises overlap a new
    # burst's — measured 2026-07-10: registry count 225→349 in ~3s at
    # plaintext Overload pinned claims at budget/budget and refused ~3k
    # streams that were within their advertised windows). Refusing what we
    # promised is a protocol-contract violation in spirit; the budget still
    # governs by shrinking future advertisements, and the promise sum is
    # itself bounded by fair-share × live connections. Both extra checks run
    # only on the would-refuse path (`new_count > budget`), so the happy path
    # costs nothing extra.
    if new_count > budget and not within_grace?(tenant_id, new_count) and
         new_count > max(budget, advertised_stream_sum(tenant_id)) do
      decrement_count(tenant_id)
      untrack_claim(tenant_id)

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
    untrack_claim(tenant_id)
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

    # Post-decrease grace windows. Read only on the would-refuse path, so it
    # adds no cost to claims that are within budget.
    :ets.new(@stream_grace_table, [
      :named_table,
      :set,
      :public,
      {:read_concurrency, true}
    ])

    # Recent connection-count peaks (fair-share churn guard). Read/written
    # only inside broadcast_budget_update — tick-frequency, not per-claim.
    :ets.new(@conn_peak_table, [
      :named_table,
      :set,
      :public
    ])

    # Per-claimant outstanding-claim ledger for the :DOWN janitor.
    :ets.new(@claimant_table, [
      :named_table,
      :ordered_set,
      :public,
      {:write_concurrency, true}
    ])

    # Already-monitored claimants (cast dampening; see @monitored_table).
    :ets.new(@monitored_table, [
      :named_table,
      :set,
      :public,
      {:read_concurrency, true}
    ])

    config = load_config()

    # Standing interval, NOT a self-rescheduling send_after chain: with a
    # chain, one lost :tick (observed live 2026-07-25 after dev-reloader
    # module churn — timer dead, ~zero reductions since boot) silently stops
    # AIMD recovery, idle resets, grace maintenance, and table self-heal
    # until the next process restart. send_interval only stops if this
    # process dies, and then init re-arms it. Pileup is a non-issue: the
    # handler runs in µs–ms against a 2s period.
    {:ok, timer_ref} = :timer.send_interval(config.tick_ms, :tick)

    # Cache stable startup values in persistent_term so hot-path functions can read
    # them without calling load_config() (two Application.get_env calls) per request.
    :persistent_term.put(@initial_term_key, config.initial)
    :persistent_term.put(@min_per_conn_term_key, config.min_per_connection)

    # Create the since-boot reclaim counter exactly once — a GenServer
    # restart must not zero it (the ref lives on via persistent_term).
    if :persistent_term.get(@reclaimed_counter_key, nil) == nil do
      :persistent_term.put(@reclaimed_counter_key, :counters.new(1, []))
    end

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
       last_connection_counts: %{},
       # Per-tenant budget level at which the last AIMD decrease fired
       # (the analog of TCP's slow-start threshold) — gates how fast
       # recovery may probe back up.
       last_unsustainable_budget: %{},
       # pid => monitor ref for every live claimant, so the :DOWN janitor can
       # release claims a killed process never returned.
       claimant_monitors: %{}
     }}
  end

  @impl true
  def handle_cast({:monitor_claimant, pid}, state) do
    monitors = Map.get(state, :claimant_monitors, %{})

    cond do
      Map.has_key?(monitors, pid) ->
        {:noreply, state}

      Process.alive?(pid) ->
        ref = Process.monitor(pid)
        # Best-effort: the monitor (map + ref) is what correctness needs; the
        # monitored table only dampens repeat casts. A missing table (hot-
        # reload window) must not crash the GenServer — that would reset all
        # budget counters.
        safe_mark_monitored(pid)
        {:noreply, Map.put(state, :claimant_monitors, Map.put(monitors, pid, ref))}

      true ->
        # Claimant died between casting and this handler running — its :DOWN
        # will never arrive, so reclaim inline.
        reclaim_dead_claimant(pid, :already_dead)
        {:noreply, state}
    end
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
        open_grace_window(tenant_id, current_budget, config.tick_ms)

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

      # Record the wall ONLY when an actual decrease happened: recording
      # no-op "decreases" (budget already at min, or already at the capped
      # level) would ratchet the recovery ceiling monotonically toward min
      # for a never-idle tenant — one transient blip per recovery cycle and
      # the tenant ends up pinned at min until it goes fully idle.
      state =
        if new_budget != current_budget do
          remember_unsustainable_budget(state, tenant_id, current_budget)
        else
          state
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
        open_grace_window(tenant_id, current_budget, config.tick_ms)

        # Info, not debug: budget decreases directly cause REFUSED_STREAM for
        # clients, and the debug sink proved invisible when diagnosing the
        # 2026-07-07 load-test refusal storms.
        Logger.info(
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

      # Only record real decreases — see the matching guard in the timeout
      # handler above for the ratchet-to-min failure this prevents.
      state =
        if new_budget != current_budget do
          remember_unsustainable_budget(state, tenant_id, current_budget)
        else
          state
        end

      {:noreply, %{state | last_pressure: Map.put(state.last_pressure, tenant_id, now)}}
    end
  end

  # Memory of where the last decrease fired (the analog of TCP's slow-start
  # threshold, "ssthresh"): `level` is the budget at which pressure/timeout
  # hit, i.e. a level that just proved
  # UNSUSTAINABLE. Recovery probes fast only up to 75% of this and linearly
  # above it (see the tick's additive-increase branch) — without it, recovery
  # snapped straight back toward `initial`, re-opened the admission floodgate,
  # and bought every recovery with a fresh pool_full 503 burst (2026-07-09
  # nightly sawtooth). Overwritten on every decrease so a descent sequence
  # converges the estimate downward; cleared with the tenant's other budget
  # state when it goes idle (fresh bursts start from `initial` again).
  # `Map.get/put` (not dot access) tolerates a hot-reloaded predecessor state
  # without the key, same convention as `lcc_entry/1`.
  defp remember_unsustainable_budget(state, tenant_id, level) do
    levels = Map.get(state, :last_unsustainable_budget, %{})
    Map.put(state, :last_unsustainable_budget, Map.put(levels, tenant_id, level))
  end

  @impl true
  def handle_info(:tick, state) do
    config = state.config

    # Self-heal the janitor tables. They normally exist from init, but a
    # hot-reloaded module (dev code reloader, release hot upgrade) can run
    # this version's code against a predecessor's init that never created
    # them — found live 2026-07-25: claims went unmonitored for a whole
    # session because the monitored-table lookup failed. Runs in this
    # GenServer, so the recreated tables get the right owner.
    ensure_janitor_tables()

    # Prune stale warn-rate entries (older than 2 seconds) to bound ETS growth.
    # Done before the reduce so it runs unconditionally even if the reduce raises.
    prune_warn_rate_table()
    prune_grace_table()

    # For each tenant with an active budget, try additive increase.
    # Use reduce to collect idle tenant_ids so we can prune them from the
    # debounce maps (last_decrease / last_pressure) — otherwise those maps
    # grow unboundedly in multi-tenant deployments with tenant churn.
    {last_decrease, last_pressure, last_conn_counts, last_unsustainable_budget} =
      if table_exists?(@stream_config_table) do
        :ets.tab2list(@stream_config_table)
        |> Enum.reduce(
          {state.last_decrease, state.last_pressure, state.last_connection_counts,
           Map.get(state, :last_unsustainable_budget, %{})},
          fn {tenant_id, current_budget}, {ld, lp, lcc, unsustainable} ->
            active = get_active_count(tenant_id)

            # Grace maintenance: while demand is still above the (decreased)
            # budget, the client is mid-drain — keep the grace window alive so
            # its in-flight-replacement streams aren't refused. Once demand
            # fits the budget, compliance is reached: drop the grace.
            maintain_grace_window(tenant_id, active, current_budget, config.tick_ms)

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
                reset_idle_tenant_budget(
                  tenant_id,
                  current_budget,
                  config,
                  {ld, lp, lcc, unsustainable}
                )

              # Additive increase: probe back toward initial after an AIMD
              # decrease, TCP-style — grow whenever the wall (timeout /
              # pool_full) hasn't been hit recently, NOT when utilization is
              # low. Sustained demand instantly fills any budget, so a
              # low-utilization gate could never pass and the budget stayed
              # pinned at its decayed value for the rest of the burst
              # (observed 2026-07-08: pinned at 4096 for a whole Overload run,
              # refusing every replacement stream). Probing under load is the
              # point: if capacity is really there, the budget recovers; if
              # not, the next pool_full knocks it back down.
              #
              # Recovery is gated on the last unsustainable budget level (TCP's
              # slow-start/congestion-avoidance split):
              # BELOW 75% of the level where the last decrease fired,
              # recover fast (10% of the remaining gap per tick, floored at the
              # configured step) — that region was recently sustainable. Above
              # it, probe linearly (+increase_step per tick), but NEVER past
              # 90% of the known wall while the tenant stays active: the wall
              # was MEASURED (each decrease overwrote the memory, so a descent
              # sequence converges it onto the true limit), and re-crossing it
              # just re-runs the discovery with real client-visible errors.
              # Observed 2026-07-10: recovery climbed 8000→10000 during the
              # quiet mid-tiers of a load run (~80s of linear probing), so the
              # Overload tier rediscovered the wall from scratch — pool_full
              # 503 burst → descent → refusal-window, every run. A genuinely
              # recovered upstream still gets found: idle cleanup clears the
              # memory, so the next burst probes from `initial` again.
              # Without any gate, recovery snapped back to `initial` in ~10
              # ticks and every recovery re-opened the admission floodgate →
              # pool_full 503 burst → decrease → repeat (2026-07-09 nightly
              # sawtooth on the H2→H1 bridge scenarios).
              current_budget < config.initial and
                  not decreased_recently?(ld, lp, tenant_id, config.tick_ms) ->
                recover_tenant_budget(
                  tenant_id,
                  current_budget,
                  active,
                  config,
                  {ld, lp, lcc, unsustainable}
                )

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
                {ld, lp, maintain_fair_share(tenant_id, current_budget, config, lcc),
                 unsustainable}

              true ->
                {ld, lp, lcc, unsustainable}
            end
          end
        )
      else
        {state.last_decrease, state.last_pressure, state.last_connection_counts,
         Map.get(state, :last_unsustainable_budget, %{})}
      end

    {:noreply,
     %{
       state
       | last_decrease: last_decrease,
         last_pressure: last_pressure,
         last_connection_counts: last_conn_counts
     }
     |> Map.put(:last_unsustainable_budget, last_unsustainable_budget)}
  rescue
    e ->
      Logger.error(
        "[StreamBudget] Tick error: #{inspect(e)}\n#{Exception.format_stacktrace(__STACKTRACE__)}"
      )

      {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, reason}, state) do
    reclaim_dead_claimant(pid, reason)
    safe_unmark_monitored(pid)
    monitors = Map.get(state, :claimant_monitors, %{})
    {:noreply, Map.put(state, :claimant_monitors, Map.delete(monitors, pid))}
  end

  defp safe_mark_monitored(pid) do
    :ets.insert(@monitored_table, {pid})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp safe_unmark_monitored(pid) do
    :ets.delete(@monitored_table, pid)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # Private

  # Bump the calling process's outstanding-claim ledger entry; on the first
  # outstanding claim of an unmonitored pid, ask the GenServer to monitor us
  # so claims die with us at worst, never leak. Duplicate casts from the
  # member-check race (two 0→1 edges before the GenServer processes the
  # first cast) are deduplicated by the handler. The cast is best-effort —
  # if the GenServer is down, its tables are gone too and everything
  # restarts consistent.
  defp track_claim(tenant_id) do
    new =
      :ets.update_counter(@claimant_table, {self(), tenant_id}, {2, 1}, {{self(), tenant_id}, 0})

    # The member check is pure cast dampening — when the monitored table is
    # missing (hot-reload window before the tick's ensure_janitor_tables/0
    # recreates it), it must fail toward "not monitored" and still cast.
    # Folding it into this function's rescue silently skipped the cast and
    # left claims unmonitored (found live 2026-07-25: v2 module hot-swapped
    # onto a v1-init GenServer — ledger written, no monitor, no reclaim).
    if new == 1 and not monitored?(self()) do
      GenServer.cast(__MODULE__, {:monitor_claimant, self()})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp monitored?(pid) do
    :ets.member(@monitored_table, pid)
  rescue
    ArgumentError -> false
  end

  defp untrack_claim(tenant_id) do
    :ets.update_counter(
      @claimant_table,
      {self(), tenant_id},
      {2, -1, 0, 0},
      {{self(), tenant_id}, 0}
    )

    :ok
  rescue
    ArgumentError -> :ok
  end

  # Recreate any janitor table lost to a module/init version skew (see the
  # tick call site). Only ever runs in this GenServer, so creation is
  # race-free; logs when it actually heals something so the skew window is
  # visible in retrospect.
  defp ensure_janitor_tables do
    if :ets.whereis(@claimant_table) == :undefined do
      Logger.warning(
        "[StreamBudget] claimant ledger table missing — recreating (module/init skew)"
      )

      :ets.new(@claimant_table, [
        :named_table,
        :ordered_set,
        :public,
        {:write_concurrency, true}
      ])
    end

    if :ets.whereis(@monitored_table) == :undefined do
      Logger.warning("[StreamBudget] monitored table missing — recreating (module/init skew)")

      :ets.new(@monitored_table, [
        :named_table,
        :set,
        :public,
        {:read_concurrency, true}
      ])
    end

    # Same skew window for the since-boot reclaim counter: a hot-swapped
    # module reads/writes it defensively (0 / no-op when absent), and this
    # brings it live within one tick instead of waiting for a restart.
    if :persistent_term.get(@reclaimed_counter_key, nil) == nil do
      :persistent_term.put(@reclaimed_counter_key, :counters.new(1, []))
    end

    :ok
  end

  # Release every claim a dead process never returned. Runs in the GenServer
  # on :DOWN (or inline when the monitor cast raced the death).
  defp reclaim_dead_claimant(pid, reason) do
    entries = :ets.match_object(@claimant_table, {{pid, :_}, :_})

    Enum.each(entries, fn {{^pid, tenant_id}, count} ->
      :ets.delete(@claimant_table, {pid, tenant_id})

      if count > 0 do
        :ets.update_counter(@stream_counts_table, tenant_id, {2, -count, 0, 0}, {tenant_id, 0})

        case :persistent_term.get(@reclaimed_counter_key, nil) do
          nil -> :ok
          ref -> :counters.add(ref, 1, count)
        end

        Logger.warning(
          "[StreamBudget] Reclaimed #{count} leaked claim(s) for tenant " <>
            "#{String.slice(tenant_id, 0, 8)}... from dead claimant #{inspect(pid)} " <>
            "(exit: #{inspect(reason)})"
        )

        :telemetry.execute(
          [:reactive_proxy, :stream_budget, :reclaimed],
          %{count: count},
          %{tenant_id: tenant_id, exit_reason: reason}
        )
      end
    end)
  rescue
    ArgumentError -> :ok
  end

  # Idle tenant (no active streams): reset budget to `initial` for burst
  # protection so an AIMD-grown ceiling isn't carried into the next burst, and
  # prune the tenant's debounce/count entries. Returns the pruned
  # {last_decrease, last_pressure, last_connection_counts, unsustainable} tuple.
  defp reset_idle_tenant_budget(tenant_id, current_budget, config, {ld, lp, lcc, unsustainable}) do
    # Only broadcast if the budget was reduced by AIMD — if it's still at
    # initial, connections already have the correct max_concurrent_streams.
    if current_budget < config.initial do
      broadcast_budget_update(tenant_id, config.initial, config.min_per_connection)
    end

    :ets.delete(@stream_config_table, tenant_id)
    :ets.delete(@stream_counts_table, tenant_id)
    :ets.delete(@stream_grace_table, tenant_id)
    :ets.delete(@conn_peak_table, tenant_id)

    {Map.delete(ld, tenant_id), Map.delete(lp, tenant_id), Map.delete(lcc, tenant_id),
     Map.delete(unsustainable, tenant_id)}
  end

  # Additive-increase probe back toward `initial` after an AIMD decrease, gated
  # on the last-unsustainable level (TCP slow-start/congestion-avoidance split).
  # Returns the unchanged debounce/count tuple (recovery never prunes it).
  defp recover_tenant_budget(
         tenant_id,
         current_budget,
         active,
         config,
         {ld, lp, lcc, unsustainable}
       ) do
    {recovery_target, recovery_ceiling} =
      case Map.get(unsustainable, tenant_id) do
        nil ->
          {config.initial, config.initial}

        level ->
          # Ceiling at 85% of the measured wall. 90% was
          # calibrated while the no-op-decrease recording bug
          # (fixed 2026-07-10) was still dragging the memory
          # extra-low per episode; with honest recording the
          # 10% margin left Overload shaving the wall
          # (~0.5-3% shed per run). 85% restores the margin the
          # miscalibration was accidentally providing.
          {max(config.min, level - div(level, 4)), max(config.min, level - div(level * 15, 100))}
      end

    step =
      if current_budget < recovery_target do
        max(config.increase_step, div(recovery_target - current_budget, 10))
      else
        config.increase_step
      end

    new_budget = min(recovery_ceiling, current_budget + step)

    if new_budget > current_budget do
      set_budget_limit(tenant_id, new_budget)

      :telemetry.execute(
        [:reactive_proxy, :stream_budget, :increase],
        %{old_budget: current_budget, new_budget: new_budget},
        %{tenant_id: tenant_id, active: active}
      )

      broadcast_budget_update(tenant_id, new_budget, config.min_per_connection)
    else
      # Pinned at the recovery ceiling: skip the no-op
      # set_budget_limit and the old==new :increase telemetry
      # (which poisoned rate dashboards), but KEEP the per-tick
      # fair-share broadcast — a pinned tenant is by definition
      # in/near its overload regime, where connection churn makes
      # the stable-count gate go silent exactly when stale
      # advertisements are most oversubscribed (measured
      # 2026-07-10: replacing this broadcast with stable-count
      # maintenance alone cost several points of Overload
      # success). The broadcast recomputes per-connection shares
      # from the LIVE registry entries each time, so it is the
      # churn-following re-advertisement, and it no-ops on
      # unchanged values codec-side.
      broadcast_budget_update(tenant_id, current_budget, config.min_per_connection)
    end

    {ld, lp, lcc, unsustainable}
  end

  # last_connection_counts entry: {last_seen_count, last_broadcast_count}.
  # last_connection_counts entry: {last_seen, last_broadcast, last_broadcast_at}.
  # Tolerates older shapes from a hot-reloaded predecessor.
  defp lcc_entry({seen, broadcast, at}), do: {seen, broadcast, at}
  defp lcc_entry({seen, broadcast}), do: {seen, broadcast, nil}
  defp lcc_entry(count) when is_integer(count), do: {count, count, nil}
  defp lcc_entry(nil), do: {nil, nil, nil}

  # Total grace-episode cap, in ticks. A compliant client drains within a few
  # ticks of receiving the shrink-SETTINGS; a client still above the budget
  # after this many ticks is non-compliant (or H1 traffic, which never sees
  # SETTINGS), and letting it extend the grace forever would make every AIMD
  # decrease unenforceable — the standing-bypass defect from the 2026-07-08
  # review. After the deadline, enforcement is the real (decreased) budget.
  @grace_max_ticks 10

  # True if the claim is covered by a post-decrease grace window: the count is
  # still within the PRE-decrease budget and the window hasn't expired. Runs
  # only when a claim would otherwise be refused.
  defp within_grace?(tenant_id, new_count) do
    case :ets.lookup(@stream_grace_table, tenant_id) do
      [{^tenant_id, grace_budget, expiry, _deadline}] ->
        new_count <= grace_budget and System.monotonic_time(:millisecond) < expiry

      [] ->
        false
    end
  rescue
    ArgumentError ->
      Logger.warning(
        "[StreamBudget] grace table missing during claim check — treating as no grace"
      )

      false
  end

  # Open (or extend) the grace window for a tenant that just had its budget
  # decreased from `old_budget`. Keeps the max of any still-active grace so
  # back-to-back decreases don't shrink the window's ceiling, but the HARD
  # deadline is set once per episode — repeated decreases must not push the
  # total grace duration out indefinitely.
  defp open_grace_window(tenant_id, old_budget, tick_ms) do
    now = System.monotonic_time(:millisecond)

    {grace_budget, deadline} =
      case :ets.lookup(@stream_grace_table, tenant_id) do
        [{^tenant_id, existing, expiry, existing_deadline}] when expiry > now ->
          {max(existing, old_budget), existing_deadline}

        _ ->
          {old_budget, now + tick_ms * @grace_max_ticks}
      end

    expiry = min(now + tick_ms * 2, deadline)
    :ets.insert(@stream_grace_table, {tenant_id, grace_budget, expiry, deadline})
  rescue
    ArgumentError ->
      Logger.warning("[StreamBudget] grace table missing — post-decrease grace not recorded")
      :ok
  end

  # Tick-driven grace lifecycle: extend while the tenant's demand is still
  # above the current budget (client mid-drain after a decrease), drop as soon
  # as demand fits — but never extend past the episode's hard deadline. The
  # prune-by-expiry in `prune_grace_table/0` is only the backstop for tenants
  # that stop ticking (e.g. cleaned up mid-window).
  defp maintain_grace_window(tenant_id, active, current_budget, tick_ms) do
    case :ets.lookup(@stream_grace_table, tenant_id) do
      [{^tenant_id, grace_budget, _expiry, deadline}] ->
        now = System.monotonic_time(:millisecond)

        if active <= current_budget or now >= deadline do
          :ets.delete(@stream_grace_table, tenant_id)
        else
          expiry = min(now + tick_ms * 2, deadline)
          :ets.insert(@stream_grace_table, {tenant_id, grace_budget, expiry, deadline})
        end

      [] ->
        :ok
    end

    :ok
  rescue
    ArgumentError ->
      Logger.warning("[StreamBudget] grace table missing during tick maintenance")
      :ok
  end

  # True if either decrease lever (timeout halving or outbound-pressure nudge)
  # fired for this tenant within the last two tick periods. Gates the additive
  # increase so the sawtooth backs off before probing upward again.
  defp decreased_recently?(last_decrease, last_pressure, tenant_id, tick_ms) do
    now = System.monotonic_time(:millisecond)
    cooldown = tick_ms * 2

    recent = fn map ->
      case Map.fetch(map, tenant_id) do
        {:ok, ts} -> now - ts < cooldown
        :error -> false
      end
    end

    recent.(last_decrease) or recent.(last_pressure)
  end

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

  defp prune_grace_table do
    now = System.monotonic_time(:millisecond)

    :ets.select_delete(@stream_grace_table, [
      {{:_, :_, :"$1", :_}, [{:"=<", :"$1", now}], [true]}
    ])
  rescue
    ArgumentError ->
      Logger.warning("[StreamBudget] grace table missing during prune")
      :ok
  end

  # Live count of a tenant's HTTP/2 codec connections (the same registry
  # `broadcast_budget_update/3` dispatches to). Drives the fair-share growth
  # broadcast in the tick; `count_match/3` avoids materializing the entry list.
  defp connection_count(tenant_id) do
    Registry.count_match(ReactiveProxy.Http2HandlerRegistry, tenant_id, :_)
  rescue
    _ -> 0
  end

  # Stable-count fair-share broadcast maintenance. Shared by the healthy
  # branch (budget at/above initial) and a recovery pinned at its ceiling —
  # both need connection-count changes to re-advertise per-connection shares
  # without re-broadcasting every tick. Returns the updated
  # last_connection_counts map.
  #
  # Only push fair-share growth to a STABLE connection set. During a
  # connection ramp the count a broadcast is computed against is instantly
  # stale: an early tick that sees 50 of an incoming 200 connections hands
  # each of them budget÷50 — 4× their eventual share — the remaining 150
  # join on top and aggregate demand crosses the tenant cap →
  # REFUSED_STREAM for clients that honored every SETTINGS frame.
  #
  # Stability is a TIGHT tolerance (within 2% or ±1 of the previous tick),
  # not exact equality: an exact gate is never satisfied under steady churn
  # (count oscillating 40↔41 every tick), which pinned every connection at
  # the conservative initial advertisement forever. But the tolerance must
  # stay small: a connection RAMP moves in tens per tick and slows near its
  # end — a 10% band passed mid-ramp and re-opened the over-advertisement
  # burst (measured 2026-07-08: 3.7k refusals at Overload). Churn oscillates
  # by ones; ramps move by tens. And because the gate is keyed on the count,
  # a replacement connection joining as another leaves would never receive
  # its share — the periodic rebroadcast (every @rebroadcast_ticks) covers it.
  defp maintain_fair_share(tenant_id, budget, config, lcc) do
    count = connection_count(tenant_id)
    {last_seen, last_broadcast, last_broadcast_at} = lcc_entry(Map.get(lcc, tenant_id))
    now = System.monotonic_time(:millisecond)

    stable? =
      is_integer(last_seen) and abs(count - last_seen) <= max(1, div(count, 50))

    rebroadcast_due? =
      is_nil(last_broadcast_at) or
        now - last_broadcast_at >= config.tick_ms * @rebroadcast_ticks

    if count > 0 and stable? and (count != last_broadcast or rebroadcast_due?) do
      broadcast_budget_update(tenant_id, budget, config.min_per_connection)
      Map.put(lcc, tenant_id, {count, count, now})
    else
      new_entry = {count, last_broadcast, last_broadcast_at}

      if new_entry == {last_seen, last_broadcast, last_broadcast_at} do
        lcc
      else
        Map.put(lcc, tenant_id, new_entry)
      end
    end
  end

  # Sum of `max_concurrent_streams` currently advertised to this tenant's
  # live H2 connections — codecs keep their promise in their Registry entry
  # value (see H2HolderCodec.register_for_budget_updates), so the sum is
  # crash-consistent by construction. Non-integer values (nil registrations
  # from paths that don't advertise) contribute nothing. Consulted only on
  # the would-refuse claim path.
  defp advertised_stream_sum(tenant_id) do
    Registry.select(ReactiveProxy.Http2HandlerRegistry, [
      {{tenant_id, :_, :"$1"}, [{:is_integer, :"$1"}], [:"$1"]}
    ])
    |> Enum.sum()
  rescue
    e ->
      # Fail toward 0 (stricter admission — budget alone governs), but never
      # silently: a broken select here disables promise-sum admission and
      # refusal storms return with no other breadcrumb.
      Logger.warning(
        "[StreamBudget] advertised-sum lookup failed (promise-sum admission " <>
          "degraded to budget-only): #{Exception.message(e)}"
      )

      0
  end

  # Effective fair-share divisor: the live connection count, or the recent
  # peak while it is still fresh (see the callsite comment in
  # broadcast_budget_update/3 for why generational overlap requires this).
  # A live count at or above the stored peak — or a stale peak — replaces it.
  defp churn_peak_connections(tenant_id, live) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@conn_peak_table, tenant_id) do
      [{^tenant_id, peak, seen_at}] when peak > live and now - seen_at < @conn_peak_decay_ms ->
        peak

      _ ->
        :ets.insert(@conn_peak_table, {tenant_id, live, now})
        live
    end
  rescue
    ArgumentError -> live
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

      # Divide by the recent PEAK connection count, not just the live count.
      # A connection keeps its last-advertised share until a new SETTINGS
      # reaches it, and codecs unregister only after their last stream
      # drains — so when connection generations overlap (a draining cohort
      # plus a new burst: warmup→measured transitions, deploys, reconnect
      # storms), the SUM of outstanding advertisements computed against the
      # live count can exceed the budget by the whole overlap. Measured
      # 2026-07-10 (250ms sampler, 200-worker plaintext Overload): registry
      # count climbed 225→349 mid-burst and the active count pinned
      # 10000/10000 — refusals with no decrease and hence no grace window.
      # The peak decays after @conn_peak_decay_ms of the count staying
      # lower, restoring full shares to steady-state tenants.
      denominator = churn_peak_connections(tenant_id, connections)

      # Advertise 70% of the fair share, not 100%: budget slots are released
      # AFTER the codec drains its send queue, while a client sees a stream
      # complete as soon as the final frame arrives. A greedy-but-compliant
      # client that immediately opens a replacement stream therefore races the
      # deferred release — with the aggregate advertisement equal to the
      # budget, that race loses and the stream is refused even though the
      # client honored every SETTINGS frame. The headroom absorbs that
      # phantom-claim gap. Measured calibration: 10% too thin at 200-conn
      # full-fanout overload (~11k refusals in ~3s, 2026-07-08); 20% too
      # thin for PLAINTEXT 200-conn overload on a CPU-saturated box
      # (~4k refusals at exactly budget/budget, 2026-07-10 — fast completions
      # + slow send-queue drains stretch the phantom tail past 2k streams;
      # TLS pacing masked it on the https variants).
      per_connection = max(min_per_connection, div(budget * 7, denominator * 10))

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
      tick_ms: get.(:stream_budget_tick_ms, @default_tick_ms)
    }
  end
end
