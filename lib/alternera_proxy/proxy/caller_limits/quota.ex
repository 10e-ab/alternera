defmodule AlterneraProxy.Proxy.CallerLimits.Quota do
  @moduledoc """
  A usage plan's quota: requests per calendar day or month in UTC, counted
  per key on this node and summed over every node through the database.

  Each row of the node's table is
  `{{tenant_id, bucket, caller_key, period, window_start}, counts}`, where
  `counts` is an `:atomics` array of two: `pending`, what this node counted
  since its last flush; `shared`, the total the database held at that
  flush, every node's counts included (`CallerLimits.Flusher`). A request
  passes while `shared + pending` is below the quota, and adds one to
  `pending`. A refused request adds nothing. `rows/2` reads the rows as
  `{key, pending, shared}`; only this module touches the arrays.

  Why an array and not two counters in the row: every request of one
  caller adds to its row, and `:ets.update_counter/4` on one row queues
  every scheduler on that row's lock. Measured 2026-12-01 with 18
  schedulers counting one caller: 63,000 counts a second where one caller
  per scheduler made 2 million. An atomic add takes no lock.

  Counting adds one by compare-and-swap, only while the sum is under the
  quota, so on one node the quota passes exactly what it allows: none
  more, and none refused that would pass. A flush moving pending into
  shared shows the count twice for an instant, which errs towards
  refusing.

  So the quota is exact on one node and, in a cluster, behind by what the
  other nodes counted since the last flush (5 seconds by default). A node
  that just started has no shared total until its first flush.

  `peek/4` tells whether a request would pass without counting it, so
  `CallerLimits` can check the quota, then the rate, then count the quota:
  a request the rate refuses takes nothing of the quota.
  """

  alias AlterneraProxy.RateLimiting.RateLimitCounter

  @table :caller_limit_quota
  @pending 1
  @shared 2
  # Every period a quota can have; `drop_flushed/2` selects ended rows per
  # period, so a period missing here would keep its rows forever.
  @periods [:day, :month]

  @typedoc "A quota: `requests` per `period`."
  @type limit :: %{requests: pos_integer(), period: :day | :month}

  @typedoc "What is left in the window, and how long until it ends."
  @type state :: %{remaining: non_neg_integer(), reset_ms: non_neg_integer()}

  @doc "Every period a quota can have: what a usage plan's `quota_period` allows."
  @spec periods() :: [:day | :month]
  def periods, do: @periods

  @doc "The table the node's quota rows are in. `CallerLimits.Flusher` owns it."
  @spec table() :: atom()
  def table, do: @table

  @doc "The window `now` falls in: its start and end."
  @spec window(:day | :month, DateTime.t()) :: {DateTime.t(), DateTime.t()}
  def window(period, now),
    do: RateLimitCounter.calculate_window_boundaries(period, now)

  @doc """
  Whether a request of `key` (`{tenant_id, bucket, caller_key}`) would pass
  `limit` at `now`, without counting it.
  """
  @spec peek(:ets.table(), {String.t(), String.t(), String.t()}, limit(), DateTime.t()) ::
          {:ok, state()} | {:refuse, pos_integer(), state()}
  def peek(table \\ @table, key, limit, now) do
    {row_key, window_end} = row_key(key, limit.period, now)

    used =
      case :ets.lookup(table, row_key) do
        [{^row_key, counts}] -> :atomics.get(counts, @pending) + :atomics.get(counts, @shared)
        [] -> 0
      end

    answer(used, limit.requests, window_end, now)
  end

  @doc """
  Counts one request of `key` against `limit` at `now`: `{:ok, state}` with
  what is left after it, or `{:refuse, retry_after_ms, state}` when the
  window is used up, counting nothing.
  """
  @spec count(:ets.table(), {String.t(), String.t(), String.t()}, limit(), DateTime.t()) ::
          {:ok, state()} | {:refuse, pos_integer(), state()}
  def count(table \\ @table, key, limit, now) do
    {row_key, window_end} = row_key(key, limit.period, now)
    add_one(counts(table, row_key), limit.requests, window_end, now)
  end

  # Adds one to pending only while the sum is under the quota, by
  # compare-and-swap: a request that lost the race reads again rather than
  # adding and taking back, which refused passing requests by the hundred
  # when callers were descheduled between the add and the take-back.
  defp add_one(counts, quota, window_end, now) do
    pending = :atomics.get(counts, @pending)
    used = pending + :atomics.get(counts, @shared)

    cond do
      used >= quota ->
        answer(used, quota, window_end, now)

      :atomics.compare_exchange(counts, @pending, pending, pending + 1) == :ok ->
        {:ok, state(quota - used - 1, window_end, now)}

      true ->
        add_one(counts, quota, window_end, now)
    end
  end

  defp answer(used, quota, window_end, now) when used >= quota do
    retry_ms = max(DateTime.diff(window_end, now, :millisecond), 1)
    {:refuse, retry_ms, state(0, window_end, now)}
  end

  defp answer(used, quota, window_end, now), do: {:ok, state(quota - used, window_end, now)}

  defp state(remaining, window_end, now),
    do: %{
      remaining: max(remaining, 0),
      reset_ms: max(DateTime.diff(window_end, now, :millisecond), 0)
    }

  defp row_key({tenant_id, bucket, caller_key}, period, now) do
    {window_start, window_end} = window(period, now)
    {{tenant_id, bucket, caller_key, Atom.to_string(period), window_start}, window_end}
  end

  # The row's counts, made on its first request.
  defp counts(table, row_key) do
    case :ets.lookup(table, row_key) do
      [{^row_key, counts}] ->
        counts

      [] ->
        counts = :atomics.new(2, signed: true)

        if :ets.insert_new(table, {row_key, counts}),
          do: counts,
          else: :ets.lookup_element(table, row_key, 2)
    end
  end

  # Takes up to `n` from pending, never below 0; answers what it took.
  defp take_pending(counts, n) do
    pending = :atomics.get(counts, @pending)
    left = max(pending - n, 0)

    case :atomics.compare_exchange(counts, @pending, pending, left) do
      :ok -> pending - left
      _moved -> take_pending(counts, n)
    end
  end

  @doc """
  The rows of `table` whose key matches `key_pattern` (an `:ets` match
  pattern, `:_` for all), as `{key, pending, shared}` at the moment each
  is read.
  """
  @spec rows(:ets.table(), term()) :: [{tuple(), integer(), integer()}]
  def rows(table \\ @table, key_pattern \\ :_) do
    for {key, counts} <- :ets.match_object(table, {key_pattern, :_}),
        do: {key, :atomics.get(counts, @pending), :atomics.get(counts, @shared)}
  end

  @doc """
  Moves `pending` of `key`'s pending count into its shared total, as a
  flush that is about to write it does (`CallerLimits.Flusher`), so the
  requests on their way to the database still count. The shared total
  grows first, so for that instant a request sees the count twice, which
  errs towards refusing. Pending is clamped at 0.
  """
  @spec take(:ets.table(), tuple(), non_neg_integer()) :: :ok
  def take(table, key, pending) do
    case :ets.lookup(table, key) do
      [{^key, counts}] ->
        :atomics.add(counts, @shared, pending)
        take_pending(counts, pending)
        :ok

      [] ->
        :ok
    end
  end

  @doc """
  Gives `pending` back to `key`'s pending count and takes it from the
  shared total: a flush whose write failed. A row forgotten meanwhile
  starts again with that pending count alone.
  """
  @spec return_pending(:ets.table(), tuple(), non_neg_integer()) :: :ok
  def return_pending(table, key, pending) do
    case :ets.lookup(table, key) do
      [{^key, counts}] ->
        :atomics.add(counts, @pending, pending)
        :atomics.sub(counts, @shared, pending)

      [] ->
        :atomics.add(counts(table, key), @pending, pending)
    end

    :ok
  end

  @doc "Sets `key`'s shared total to `used`, what the database holds."
  @spec set_shared(:ets.table(), tuple(), non_neg_integer()) :: :ok
  def set_shared(table, key, used), do: :atomics.put(counts(table, key), @shared, used)

  @doc """
  Drops the rows of `table` whose window ended by `now` and that have
  nothing pending: a window that is over, flushed. Windows of one period
  do not overlap, so a row whose window start is not the start of `now`'s
  window is the only kind that can have ended; a match spec picks those
  inside ETS, and only they are copied out and checked.
  """
  @spec drop_flushed(:ets.table(), DateTime.t()) :: non_neg_integer()
  def drop_flushed(table, now) do
    spec =
      for period <- @periods do
        {current, _end} = window(period, now)
        name = Atom.to_string(period)
        {{{:_, :_, :_, name, :"$1"}, :_}, [{:"=/=", :"$1", {:const, current}}], [:"$_"]}
      end

    table
    |> :ets.select(spec)
    |> Enum.count(fn {{_t, _b, _c, period, start}, counts} = row ->
      ended?(period, start, now) and :atomics.get(counts, @pending) == 0 and
        delete(table, row, 0)
    end)
  end

  # A start other than the current one may also be a window ahead of
  # `now` (a request's clock a moment past the flusher's at midnight).
  defp ended?(period, window_start, now) do
    {_start, window_end} = window(String.to_existing_atom(period), window_start)
    DateTime.compare(window_end, now) != :gt
  end

  @doc """
  Drops the rows of `table` whose key `key_pattern` (an `:ets` match
  pattern, `:_` for any part) matches: a caller whose counts were reset
  starts the window from nothing on this node. Only the matching rows are
  copied out of ETS.
  """
  @spec forget(:ets.table(), tuple()) :: non_neg_integer()
  def forget(table \\ @table, key_pattern) do
    table
    |> :ets.match_object({key_pattern, :_})
    |> Enum.count(fn {_key, counts} = row ->
      delete(table, row, :atomics.get(counts, @pending))
    end)
  end

  # Deletes a row whose pending count read `seen`. The row holds the same
  # array whatever it counts, so the delete cannot tell a request counted
  # since the read; one that was is carried into the key's new row rather
  # than lost with the old. Only a request that read the row before the
  # delete and adds after the second read below still goes uncounted.
  defp delete(table, {key, counts} = row, seen) do
    :ets.delete_object(table, row)

    case :atomics.get(counts, @pending) - seen do
      late when late > 0 -> :atomics.add(counts(table, key), @pending, late)
      _none -> :ok
    end

    true
  end
end
