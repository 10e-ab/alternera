defmodule Alternera.Proxy.Streaming.H1PoolSweeper do
  @moduledoc """
  Idle-pool sweeper for `H1ConnectionPool`. Closes the FR-017a
  idle-teardown requirement.

  ## Activity tracking

  The sweeper owns a public ETS table (`@activity_table`) keyed by pool
  pid. `H1ConnectionPool.transaction/3` writes `monotonic_time` to the
  table on every checkout. The sweeper, on each tick, terminates pools
  whose last activity is older than `:close_ms`.

  This pull-from-ETS model is why we don't infer idleness from
  a pool status read alone: with the production 30s tick interval, a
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

  alias Alternera.Proxy.Streaming.{H1ConnectionPool, H1PoolRegistry, H1PoolSupervisor}

  @activity_table :h1_pool_activity
  # In-flight transactions as {pool_pid, caller_pid} rows (duplicate_bag).
  # Sweeper refuses to terminate any pool with a LIVE caller row,
  # regardless of how stale its activity timestamp looks. W8.8: rows carry
  # the caller pid (not a bare counter) because `mark_idle/1` runs in an
  # `after` block that a brutal kill of the caller skips — a stuck counter
  # wedged the pool as busy forever; a dead caller's row is prunable.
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
  When the pool last saw activity, as `System.monotonic_time(:millisecond)`,
  or `nil` when it has no row. `H1ConnectionPool` orders a tenant's idle
  pools by it when the tenant is at its pool bound.
  """
  @spec last_activity(pid()) :: integer() | nil
  def last_activity(pool_pid) do
    case :ets.whereis(@activity_table) do
      :undefined ->
        nil

      _ ->
        case :ets.lookup(@activity_table, pool_pid) do
          [{^pool_pid, last_ms}] -> last_ms
          [] -> nil
        end
    end
  end

  @doc """
  Register the calling process as holding an in-flight transaction on a
  pool. Called by `H1ConnectionPool.transaction/3` before checkout. Pair
  with `mark_idle/1` in an `after` block. A caller has at most one
  transaction per pool in flight at a time (retries are sequential), so
  the `{pool, caller}` row is unique in practice.
  """
  @spec mark_busy(pid()) :: :ok
  def mark_busy(pool_pid) do
    case :ets.whereis(@busy_table) do
      :undefined -> :ok
      _ -> :ets.insert(@busy_table, {pool_pid, self()})
    end

    :ok
  end

  @doc "Remove the calling process's in-flight row. Pair with `mark_busy/1`."
  @spec mark_idle(pid()) :: :ok
  def mark_idle(pool_pid) do
    case :ets.whereis(@busy_table) do
      :undefined -> :ok
      _ -> :ets.delete_object(@busy_table, {pool_pid, self()})
    end

    :ok
  end

  @doc """
  True when no live caller has a transaction in flight on the pool — the
  same test the sweeper applies before an idle teardown (a row whose caller
  died is pruned on the way). A queued checkout counts as in flight, so a
  pool a caller is waiting on is never idle. `PoolManager` uses this to
  decide when a retired pool can be terminated without failing a request.
  """
  @spec idle?(pid()) :: boolean()
  def idle?(pool_pid), do: not busy?(pool_pid)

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
          else
            # A pool in use is never asked whether it is busy, and its dead
            # callers would stay counted in flight on their shard for good:
            # prune them on every pass.
            _ = busy?(pool_pid)
          end
      end
    end)

    prune_dead_pool_rows()
  end

  # W8.8: rows keyed by a dead pool pid leak forever otherwise — the sweep
  # above only visits pools still in the registry, and a pool removed via
  # `stop_tenant/1` or a crash is not. Tables are tiny (one row per pool /
  # in-flight transaction), so a full scan per tick is cheap.
  defp prune_dead_pool_rows do
    for {pool_pid, _} <- :ets.tab2list(@activity_table),
        not Process.alive?(pool_pid) do
      :ets.delete(@activity_table, pool_pid)
      :ets.delete(@busy_table, pool_pid)
    end

    for {pool_pid, _caller} <- :ets.tab2list(@busy_table),
        not Process.alive?(pool_pid) do
      :ets.delete(@busy_table, pool_pid)
    end

    :ok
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
        # W8.8: a row whose caller died mid-transaction (brutal kill skipped
        # the `after`-block mark_idle) must not wedge the pool as busy —
        # prune it, keeping only live callers.
        @busy_table
        |> :ets.lookup(pool_pid)
        |> Enum.filter(fn {_pool, caller} = row ->
          if Process.alive?(caller) do
            true
          else
            Logger.warning(
              "[H1PoolSweeper] pruning busy row for dead caller #{inspect(caller)} " <>
                "on pool #{inspect(pool_pid)} (caller killed mid-transaction)"
            )

            # Its place on the shard too, which its `after` block never gave
            # back: once, whoever prunes the row (this runs in any caller of
            # `idle?/1`) and however many rows a `{:retry, _}` left of it.
            if :ets.select_delete(@busy_table, [{row, [], [true]}]) > 0 do
              H1ConnectionPool.forget_caller(pool_pid)
            end

            false
          end
        end)
        |> Kernel.!=([])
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
        # duplicate_bag: one {pool_pid, caller_pid} row per in-flight
        # transaction (several callers can hold workers of one pool
        # concurrently).
        :ets.new(@busy_table, [
          :duplicate_bag,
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
