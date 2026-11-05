defmodule AlterneraProxy.Proxy.CallerLimits.Rate do
  @moduledoc """
  A usage plan's rate, counted per key with the generic cell rate algorithm
  (GCRA): one integer per key, the theoretical arrival time (TAT) of the
  next request, in a public ETS table this process owns.

  For a rate of `requests` per `per_seconds` with a `burst`, the emission
  interval is `T = per_seconds / requests` and the tolerance
  `τ = T × (burst − 1)`. A request at `now` passes when `TAT − τ ≤ now`, and
  moves the key's TAT to `max(TAT, now) + T`. So `burst` requests pass at
  once after a quiet spell, and then one every `T`. A refused request
  changes nothing, and waits `TAT − τ − now`.

  Times are monotonic microseconds: the state never leaves this node, so
  in a cluster each node holds a caller to the rate on its own. The write is a
  compare-and-swap (`:ets.select_replace/2` on the TAT read), retried when
  another process moved the key in between, so concurrent callers of one
  key never pass more than the rate allows.

  A key whose TAT is in the past is the same as no key, so the sweep every
  minute deletes those rows.
  """

  use GenServer

  require Logger

  @table :caller_limit_rate
  @sweep_ms 60_000
  @max_attempts 16

  @typedoc "A rate: requests per `per_seconds`, `burst` at once."
  @type limit :: %{requests: pos_integer(), per_seconds: pos_integer(), burst: pos_integer()}

  @typedoc """
  What a check found: `remaining`, how many could pass right now after this
  one; `reset_ms`, until the key is back to a full burst.
  """
  @type state :: %{remaining: non_neg_integer(), reset_ms: non_neg_integer()}

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The table the node's rate rows are in."
  @spec table() :: atom()
  def table, do: @table

  @doc "Now, in the monotonic microseconds `check/4` counts in."
  @spec now() :: integer()
  def now, do: System.monotonic_time(:microsecond)

  @doc """
  Counts one request of `key` against `limit` at `now` (`now/0`), in `table`.
  `{:ok, state}` when it passes, `{:refuse, retry_after_ms, state}` when it
  does not.
  """
  @spec check(:ets.table(), term(), limit(), integer()) ::
          {:ok, state()} | {:refuse, pos_integer(), state()}
  def check(table \\ @table, key, limit, now) do
    interval = interval_us(limit)
    tolerance = interval * (limit.burst - 1)
    attempt(table, key, interval, tolerance, limit.burst, now, @max_attempts)
  end

  defp attempt(table, key, interval, tolerance, burst, now, attempts) do
    stored = lookup(table, key)
    tat = max(stored || now, now)

    if tat - tolerance > now do
      retry_us = tat - tolerance - now
      {:refuse, max(ceil_div(retry_us, 1000), 1), state(tat, now, interval, tolerance, burst)}
    else
      new_tat = tat + interval

      if swap(table, key, stored, new_tat) do
        {:ok, state(new_tat, now, interval, tolerance, burst)}
      else
        retry(table, key, interval, tolerance, burst, now, attempts)
      end
    end
  end

  defp retry(table, key, interval, tolerance, burst, now, attempts) when attempts > 1,
    do: attempt(table, key, interval, tolerance, burst, now, attempts - 1)

  # Sixteen lost races in a row: a key this hot is over its rate anyway.
  # Logged at debug: a caller flooding one key would otherwise write a
  # warning per request; the refusal itself is counted by `CallerLimits`.
  defp retry(_table, key, interval, tolerance, burst, now, _attempts) do
    Logger.debug("[CallerLimits.Rate] gave up on a contended key #{inspect(key)}")

    {:refuse, max(ceil_div(interval, 1000), 1),
     state(now + interval, now, interval, tolerance, burst)}
  end

  defp lookup(table, key) do
    case :ets.lookup(table, key) do
      [{^key, tat}] -> tat
      [] -> nil
    end
  end

  defp swap(table, key, nil, new_tat), do: :ets.insert_new(table, {key, new_tat})

  defp swap(table, key, old_tat, new_tat) do
    :ets.select_replace(table, [{{key, old_tat}, [], [{{{:const, key}, new_tat}}]}]) == 1
  end

  # How many more could pass now, and how long until a full burst again.
  defp state(tat, now, interval, tolerance, burst) do
    ahead = max(tat - now, 0)
    remaining = div(max(tolerance - ahead + interval, 0), interval)
    %{remaining: min(max(remaining, 0), burst), reset_ms: ceil_div(ahead, 1000)}
  end

  defp interval_us(%{requests: requests, per_seconds: per_seconds}),
    do: max(div(per_seconds * 1_000_000, requests), 1)

  defp ceil_div(a, b), do: div(a + b - 1, b)

  @doc """
  Drops `keys` from `table`: a caller whose counts were reset starts with a
  full burst.
  """
  @spec forget(:ets.table(), (term() -> boolean())) :: non_neg_integer()
  def forget(table \\ @table, match?) do
    table
    |> :ets.tab2list()
    |> Enum.count(fn {key, _tat} = row -> match?.(key) and :ets.delete_object(table, row) end)
  end

  @doc "Deletes the rows of `table` whose TAT is before `now`: they hold a full burst."
  @spec sweep(:ets.table(), integer()) :: non_neg_integer()
  def sweep(table \\ @table, now) do
    :ets.select_delete(table, [{{:_, :"$1"}, [{:<, :"$1", now}], [true]}])
  end

  @impl GenServer
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    schedule_sweep()
    {:ok, %{}}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    sweep(now())
    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_ms)
end
