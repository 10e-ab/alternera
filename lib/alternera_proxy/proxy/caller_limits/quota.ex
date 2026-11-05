defmodule AlterneraProxy.Proxy.CallerLimits.Quota do
  @moduledoc """
  A usage plan's quota: requests per calendar day or month in UTC, counted
  per key on this node and summed over every node through the database.

  Each row of the node's table is
  `{{tenant_id, bucket, caller_key, period, window_start}, pending, shared}`:
  `pending`, what this node counted since its last flush; `shared`, the
  total the database held at that flush, every node's counts included
  (`CallerLimits.Flusher`). A request passes while `shared + pending` is
  below the quota, and adds one to `pending`. A refused request adds
  nothing.

  Counting adds one and takes it back when the sum went over, so under a
  burst of concurrent requests at the limit one that would pass can be
  refused for that instant; the quota errs towards refusing and never lets
  more through than it allows.

  So the quota is exact on one node and, in a cluster, behind by what the
  other nodes counted since the last flush (5 seconds by default). A node
  that just started has no shared total until its first flush.

  `peek/4` tells whether a request would pass without counting it, so
  `CallerLimits` can check the quota, then the rate, then count the quota:
  a request the rate refuses takes nothing of the quota.
  """

  alias AlterneraProxy.RateLimiting.RateLimitCounter

  @table :caller_limit_quota

  @typedoc "A quota: `requests` per `period`."
  @type limit :: %{requests: pos_integer(), period: :day | :month}

  @typedoc "What is left in the window, and how long until it ends."
  @type state :: %{remaining: non_neg_integer(), reset_ms: non_neg_integer()}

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
    used = used(table, row_key)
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
    pending = :ets.update_counter(table, row_key, {2, 1}, {row_key, 0, 0})
    used = pending + shared(table, row_key)

    if used > limit.requests do
      # Clamped at 0: a flush between the count and this take-back has
      # already moved the one into `shared`, and a negative pending would
      # hide the next real request from the database.
      :ets.update_counter(table, row_key, {2, -1, 0, 0})
      answer(used - 1, limit.requests, window_end, now)
    else
      {:ok, state(limit.requests - used, window_end, now)}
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

  defp used(table, row_key) do
    case :ets.lookup(table, row_key) do
      [{^row_key, pending, shared}] -> pending + shared
      [] -> 0
    end
  end

  defp shared(table, row_key) do
    case :ets.lookup(table, row_key) do
      [{^row_key, _pending, shared}] -> shared
      [] -> 0
    end
  end

  @doc """
  Drops the rows of `table` that `match?` (given the row key) picks: a
  caller whose counts were reset starts the window from nothing on this
  node.
  """
  @spec forget(:ets.table(), (tuple() -> boolean())) :: non_neg_integer()
  def forget(table \\ @table, match?) do
    table
    |> :ets.tab2list()
    |> Enum.count(fn {key, _pending, _shared} = row ->
      match?.(key) and :ets.delete_object(table, row)
    end)
  end
end
