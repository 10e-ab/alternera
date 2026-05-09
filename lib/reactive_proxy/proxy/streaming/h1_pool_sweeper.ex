defmodule ReactiveProxy.Proxy.Streaming.H1PoolSweeper do
  @moduledoc """
  Idle-pool sweeper for `H1ConnectionPool`. Closes the FR-017a
  idle-teardown requirement.

  ## Activity tracking

  The sweeper owns a public ETS table (`@activity_table`) keyed by pool
  pid. `H1ConnectionPool.transaction/3` writes `monotonic_time` to the
  table on every checkout. The sweeper, on each tick, terminates pools
  whose last activity is older than `:close_ms`.

  This pull-from-ETS model is why we don't infer idleness from
  `:poolboy.status/1` alone: with the production 30s tick interval, a
  burst of sub-millisecond transactions could complete entirely between
  ticks and the sweeper would never observe the checkout — torn-down
  hot pools would be the result.

  Brand-new pools get one full `:close_ms` grace period: on first
  observation, the sweeper inserts `now` as the activity time.

  ## Lifecycle

  Always running in the supervision tree (no opt-out). Tests can start
  a second instance with a different name and a tighter tick — the ETS
  table is created idempotently via `:ets.whereis/1`, so multiple
  sweepers can share it without conflict.
  """

  use GenServer
  require Logger

  alias ReactiveProxy.Proxy.Streaming.{H1PoolRegistry, H1PoolSupervisor}

  @activity_table :h1_pool_activity
  # Per-pool counter of currently-checked-out workers (transactions in
  # flight). Sweeper refuses to terminate any pool with an active
  # checkout, regardless of how stale its activity timestamp looks.
  @busy_table :h1_pool_busy
  @default_check_ms 30_000
  @default_close_ms 60_000

  ## ── public API ─────────────────────────────────────────────────────────

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Record activity for a pool pid. Called by `H1ConnectionPool.transaction/3`
  at both start and end of each transaction. Cheap (one ETS write);
  no-op if no sweeper has ever started.
  """
  @spec mark_activity(pid()) :: :ok
  def mark_activity(pool_pid) do
    case :ets.whereis(@activity_table) do
      :undefined ->
        :ok

      _ ->
        :ets.insert(@activity_table, {pool_pid, System.monotonic_time(:millisecond)})
        :ok
    end
  end

  @doc """
  Increment the in-flight transaction counter for a pool. Called by
  `H1ConnectionPool.transaction/3` before checkout. Pair with
  `mark_idle/1` in an `after` block.
  """
  @spec mark_busy(pid()) :: :ok
  def mark_busy(pool_pid) do
    case :ets.whereis(@busy_table) do
      :undefined -> :ok
      _ -> :ets.update_counter(@busy_table, pool_pid, 1, {pool_pid, 0})
    end

    :ok
  end

  @doc "Decrement the in-flight counter. Pair with `mark_busy/1`."
  @spec mark_idle(pid()) :: :ok
  def mark_idle(pool_pid) do
    case :ets.whereis(@busy_table) do
      :undefined -> :ok
      _ -> :ets.update_counter(@busy_table, pool_pid, -1, {pool_pid, 0})
    end

    :ok
  end

  ## ── GenServer ──────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    ensure_activity_table()
    ensure_busy_table()

    state = %{
      check_ms: Keyword.get(opts, :check_ms, @default_check_ms),
      close_ms: Keyword.get(opts, :close_ms, @default_close_ms)
    }

    schedule_tick(state.check_ms)
    {:ok, state}
  end

  @impl true
  def handle_info(:tick, state) do
    sweep(state)
    schedule_tick(state.check_ms)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  ## ── sweep loop ────────────────────────────────────────────────────────

  defp sweep(state) do
    now = System.monotonic_time(:millisecond)
    entries = list_pool_entries()

    Enum.each(entries, fn {key, pool_pid} ->
      case :ets.lookup(@activity_table, pool_pid) do
        [] ->
          # First time observing this pool — give it a full close_ms grace.
          :ets.insert(@activity_table, {pool_pid, now})

        [{^pool_pid, last_ms}] ->
          if now - last_ms >= state.close_ms do
            maybe_terminate(pool_pid, key)
          end
      end
    end)
  end

  # NimblePool doesn't expose a `:status` API, so we use our own busy
  # counter (`mark_busy/1` / `mark_idle/1` in `H1ConnectionPool.transaction/3`)
  # plus the activity timestamp. A pool with active checkouts is never
  # torn down regardless of how stale its activity timestamp looks.
  defp maybe_terminate(pool_pid, key) do
    cond do
      not Process.alive?(pool_pid) ->
        :ets.delete(@activity_table, pool_pid)
        :ets.delete(@busy_table, pool_pid)

      busy?(pool_pid) ->
        :ok

      true ->
        terminate_pool(pool_pid, key)
    end
  end

  defp busy?(pool_pid) do
    # Table may not exist yet in fresh deploys / hot-reload sequences.
    # Default to "busy" so we don't tear down a pool we can't reason
    # about — sweeper will reconsider on the next tick after init has
    # ensured the tables.
    case :ets.whereis(@busy_table) do
      :undefined ->
        true

      _ ->
        case :ets.lookup(@busy_table, pool_pid) do
          [{^pool_pid, n}] when n > 0 -> true
          _ -> false
        end
    end
  end

  defp terminate_pool(pid, key) do
    case DynamicSupervisor.terminate_child(H1PoolSupervisor, pid) do
      :ok ->
        :ets.delete(@activity_table, pid)
        :ets.delete(@busy_table, pid)
        Logger.debug("[H1PoolSweeper] terminated idle pool #{inspect(key)}")

      {:error, reason} ->
        Logger.warning(
          "[H1PoolSweeper] failed to terminate idle pool #{inspect(key)}: #{inspect(reason)}"
        )
    end
  end

  defp list_pool_entries do
    Registry.select(H1PoolRegistry, [{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2"}}]}])
  end

  defp schedule_tick(check_ms) do
    Process.send_after(self(), :tick, check_ms)
  end

  defp ensure_activity_table do
    case :ets.whereis(@activity_table) do
      :undefined ->
        :ets.new(@activity_table, [
          :public,
          :named_table,
          {:write_concurrency, true},
          {:read_concurrency, true}
        ])

      _ref ->
        :ok
    end
  end

  defp ensure_busy_table do
    case :ets.whereis(@busy_table) do
      :undefined ->
        :ets.new(@busy_table, [
          :public,
          :named_table,
          {:write_concurrency, true},
          {:read_concurrency, true}
        ])

      _ref ->
        :ok
    end
  end
end
