defmodule AlterneraProxy.Proxy.CallerLimits.Flusher do
  @moduledoc """
  Moves this node's quota counts (`CallerLimits.Quota`) into
  `caller_quota_usage` and reads every node's totals back, every
  `caller_limits_flush_ms` (5,000 by default).

  Each tick takes the pending count of every row out of the table (an
  `:ets.update_counter/3` that subtracts what it read, so a request counted
  meanwhile stays pending), adds them to the database in one
  `INSERT … ON CONFLICT DO UPDATE SET used = used + EXCLUDED.used RETURNING
  used`, and sets each row's shared total to what came back. The rows with
  nothing pending are read back with one `SELECT`. A failed write puts the
  counts back, logs an error and is retried on the next tick; meanwhile the
  quota is checked against the node's own numbers.

  Rows of windows that have ended are dropped from the table at each tick
  once flushed; once an hour, rows of windows that ended more than
  `caller_quota_retention_days` (90) ago are deleted from the database.

  Telemetry: `[:alternera_proxy, :caller_limits, :flush]` with `rows` and
  `duration` (native units) after each tick that wrote or read anything.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.Proxy.CallerLimits.Quota
  alias AlterneraProxy.Repo

  @sweep_every_ms 3_600_000
  @chunk 500

  @doc false
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Flushes now and waits for it (tests, and a reset)."
  @spec flush(GenServer.server()) :: :ok
  def flush(server \\ __MODULE__), do: GenServer.call(server, :flush, 30_000)

  @impl GenServer
  def init(opts) do
    table = Keyword.get(opts, :table, Quota.table())

    if Keyword.get(opts, :own_table, true) do
      :ets.new(table, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])
    end

    state = %{
      table: table,
      flush_ms: Keyword.get(opts, :flush_ms, config(:caller_limits_flush_ms, 5_000)),
      retention_days: config(:caller_quota_retention_days, 90),
      clock: Keyword.get(opts, :clock, &DateTime.utc_now/0),
      last_sweep: nil
    }

    if Keyword.get(opts, :tick, config(:flusher_tick, true)), do: schedule(state)
    {:ok, state}
  end

  @impl GenServer
  def handle_call(:flush, _from, state), do: {:reply, :ok, run(state)}

  @impl GenServer
  def handle_info(:tick, state) do
    state = run(state)
    schedule(state)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule(state), do: Process.send_after(self(), :tick, state.flush_ms)

  defp run(state) do
    started = System.monotonic_time()
    now = state.clock.()
    rows = :ets.tab2list(state.table)
    {pending, idle} = Enum.split_with(rows, fn {_key, pending, _shared} -> pending > 0 end)

    taken = take(state.table, pending)
    written = write(state.table, taken, now)
    read = read_back(state.table, Enum.map(idle, &elem(&1, 0)))
    drop_ended(state.table, now)

    if written + read > 0 do
      :telemetry.execute(
        [:alternera_proxy, :caller_limits, :flush],
        %{rows: written + read, duration: System.monotonic_time() - started},
        %{}
      )
    end

    maybe_sweep(state, now)
  end

  # Takes each row's pending count out of the table, leaving what was
  # counted since the read, and moves it into the shared total in the same
  # update, so the requests in flight to the database still count against
  # the quota until the write answers with the new total. Clamped at 0: a
  # refused request's take-back (`Quota.count/4`) between the read and
  # this update would otherwise leave -1 and hide the next real request;
  # clamped, that one request is counted once too many, towards refusing.
  defp take(table, rows) do
    for {key, pending, _shared} <- rows do
      :ets.update_counter(table, key, [{2, -pending, 0, 0}, {3, pending}])
      {key, pending}
    end
  end

  defp write(_table, [], _now), do: 0

  defp write(table, taken, now) do
    taken
    |> Enum.chunk_every(@chunk)
    |> Enum.reduce(0, fn chunk, written ->
      case upsert(chunk, now) do
        {:ok, totals} ->
          Enum.each(totals, fn {key, used} -> set_shared(table, key, used) end)
          written + length(chunk)

        {:error, error} ->
          Logger.error(
            "[CallerLimits.Flusher] could not write #{length(chunk)} quota counts, " <>
              "kept for the next flush: #{inspect(error)}"
          )

          # Kept as pending again. Not idempotent: a write that timed out
          # here but committed is counted twice next flush, which errs
          # towards refusing.
          Enum.each(chunk, fn {key, pending} ->
            restore(table, key, pending)
          end)

          written
      end
    end)
  end

  defp restore(table, key, pending) do
    :ets.update_counter(table, key, [{2, pending}, {3, -pending}])
  rescue
    # The row went (its window ended and was dropped): count it afresh.
    ArgumentError -> :ets.update_counter(table, key, {2, pending}, {key, 0, 0})
  end

  defp upsert(chunk, now) do
    {values, params} =
      chunk
      |> Enum.with_index()
      |> Enum.map_reduce([], fn {{{tenant_id, bucket, caller_key, period, window_start}, n}, i},
                                params ->
        base = i * 7

        {"($#{base + 1}, $#{base + 2}, $#{base + 3}, $#{base + 4}, $#{base + 5}, $#{base + 6}, $#{base + 7})",
         params ++
           [
             Ecto.UUID.dump!(tenant_id),
             caller_key,
             bucket,
             period,
             DateTime.truncate(window_start, :second),
             n,
             DateTime.truncate(now, :microsecond)
           ]}
      end)

    sql = """
    INSERT INTO caller_quota_usage
      (tenant_id, caller_key, bucket, period, window_start, used, updated_at)
    VALUES #{Enum.join(values, ", ")}
    ON CONFLICT (tenant_id, caller_key, bucket, period, window_start)
    DO UPDATE SET used = caller_quota_usage.used + EXCLUDED.used,
                  updated_at = EXCLUDED.updated_at
    RETURNING tenant_id, caller_key, bucket, period, window_start, used
    """

    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &total/1)}
      {:error, error} -> {:error, error}
    end
  rescue
    error -> {:error, error}
  end

  defp read_back(_table, []), do: 0

  defp read_back(table, keys) do
    keys
    |> Enum.chunk_every(@chunk)
    |> Enum.reduce(0, fn chunk, read ->
      case select(chunk) do
        {:ok, totals} ->
          Enum.each(totals, fn {key, used} -> set_shared(table, key, used) end)
          read + length(totals)

        {:error, error} ->
          Logger.error(
            "[CallerLimits.Flusher] could not read #{length(chunk)} quota totals: #{inspect(error)}"
          )

          read
      end
    end)
  end

  defp select(keys) do
    {tuples, params} =
      keys
      |> Enum.with_index()
      |> Enum.map_reduce([], fn {{tenant_id, bucket, caller_key, period, window_start}, i},
                                params ->
        base = i * 5

        {"($#{base + 1}::uuid, $#{base + 2}, $#{base + 3}, $#{base + 4}, $#{base + 5}::timestamp)",
         params ++
           [
             Ecto.UUID.dump!(tenant_id),
             caller_key,
             bucket,
             period,
             DateTime.truncate(window_start, :second)
           ]}
      end)

    sql = """
    SELECT tenant_id, caller_key, bucket, period, window_start, used
    FROM caller_quota_usage
    WHERE (tenant_id, caller_key, bucket, period, window_start) IN (#{Enum.join(tuples, ", ")})
    """

    case Repo.query(sql, params) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &total/1)}
      {:error, error} -> {:error, error}
    end
  rescue
    error -> {:error, error}
  end

  defp total([tenant_id, caller_key, bucket, period, window_start, used]) do
    window_start = window_start |> to_datetime() |> Map.put(:microsecond, {0, 0})
    {{Ecto.UUID.cast!(tenant_id), bucket, caller_key, period, window_start}, used}
  end

  defp to_datetime(%DateTime{} = dt), do: dt
  defp to_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")

  defp set_shared(table, key, used) do
    case :ets.lookup(table, key) do
      [{^key, _pending, _shared}] -> :ets.update_element(table, key, {3, used})
      [] -> :ets.insert(table, {key, 0, used})
    end
  end

  # A row of an ended window with nothing pending is of no further use.
  defp drop_ended(table, now) do
    for {{_tenant, _bucket, _caller, period, window_start} = key, 0, _shared} <-
          :ets.tab2list(table),
        ended?(period, window_start, now) do
      :ets.delete_object(table, {key, 0, :ets.lookup_element(table, key, 3)})
    end
  rescue
    ArgumentError -> :ok
  end

  defp ended?(period, window_start, now) do
    {_start, window_end} = Quota.window(String.to_existing_atom(period), window_start)
    DateTime.compare(window_end, now) != :gt
  end

  defp maybe_sweep(%{last_sweep: last} = state, now) do
    if is_nil(last) or DateTime.diff(now, last, :millisecond) >= @sweep_every_ms do
      sweep(now, state.retention_days)
      %{state | last_sweep: now}
    else
      state
    end
  end

  @doc """
  Deletes the rows of windows that ended more than `retention_days` before
  `now`: a day window that started before `now − retention − 1 day`, a month
  window that started before the month `now − retention` falls in.
  """
  @spec sweep(DateTime.t(), pos_integer()) :: non_neg_integer()
  def sweep(now, retention_days) do
    cutoff = DateTime.add(now, -retention_days * 86_400, :second)
    day_cutoff = DateTime.add(cutoff, -86_400, :second) |> DateTime.truncate(:second)
    {month_start, _end} = Quota.window(:month, cutoff)

    case Repo.query(
           """
           DELETE FROM caller_quota_usage
           WHERE (period = 'day' AND window_start < $1)
              OR (period = 'month' AND window_start < $2)
           """,
           [day_cutoff, DateTime.truncate(month_start, :second)]
         ) do
      {:ok, %{num_rows: n}} ->
        n

      {:error, error} ->
        Logger.error("[CallerLimits.Flusher] could not delete old quota rows: #{inspect(error)}")
        0
    end
  end

  defp config(key, default) do
    Application.get_env(:alternera_proxy, :caller_limits, [])
    |> Keyword.get(key, default)
  end
end
