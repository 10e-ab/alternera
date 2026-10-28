defmodule AlterneraProxyWeb.ProxyMonitor.Shared.StatsRefresh do
  @moduledoc """
  When a monitor tab re-reads its statistics panel from the database.

  The HTTP, WebSocket Sessions and Connections tabs read their statistics
  with every list load. Between loads the parent sends the active tab a
  `stats_tick` with each health check (every 5s while the browser tab is
  visible), carrying the tick's own monotonic time, and the tab re-reads the
  statistics, and only those, when `due?/3` says so. Reads made with a list
  load are never held back; they only move the clock a tick is measured from.

  Each tab keeps when its last statistics read finished and how long it took,
  both from `timed/1`.
  """

  # How old a tab's statistics may get before a tick re-reads them. The tick
  # arrives every 5s, which is more often than an aggregate is worth running.
  @interval_ms 30_000

  # A re-read also waits this many times the last read's duration, so a slow
  # aggregate on a busy tenant cannot keep the database occupied.
  @backoff_factor 10

  @doc """
  Whether a tick at `now_ms` should re-read the statistics.

  Times are monotonic milliseconds. `finished_at_ms` is when the last read
  finished, nil when there has been none, and `duration_ms` is how long it
  took. A read is due once #{div(@interval_ms, 1000)}s have passed since the
  last one, and not before #{@backoff_factor} times its duration has: a 2s read
  is due again after 30s, a 5s read after 50s.
  """
  @spec due?(integer(), integer() | nil, non_neg_integer() | nil) :: boolean()
  def due?(_now_ms, nil, _duration_ms), do: true

  def due?(now_ms, finished_at_ms, duration_ms) do
    elapsed = now_ms - finished_at_ms

    elapsed >= @interval_ms and elapsed >= @backoff_factor * duration_ms
  end

  @doc """
  Runs `read` and returns `{result, finished_at_ms, duration_ms}`, the two
  numbers a tab keeps for `due?/3`.
  """
  @spec timed((-> result)) :: {result, integer(), non_neg_integer()} when result: var
  def timed(read) when is_function(read, 0) do
    started_at = System.monotonic_time(:millisecond)
    result = read.()
    finished_at = System.monotonic_time(:millisecond)

    {result, finished_at, finished_at - started_at}
  end
end
