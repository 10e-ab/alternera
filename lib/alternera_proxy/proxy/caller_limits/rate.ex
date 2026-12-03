defmodule AlterneraProxy.Proxy.CallerLimits.Rate do
  @moduledoc """
  A usage plan's rate, counted per key with the generic cell rate algorithm
  (GCRA): one integer per key, the theoretical arrival time (TAT) of the
  next request, in an `:atomics` cell that the key's row of a public ETS
  table this process owns holds (`{key, cell}`).

  For a rate of `requests` per `per_seconds` with a `burst`, the emission
  interval is `T = per_seconds / requests` and the tolerance
  `τ = T × (burst − 1)`. A request at `now` passes when `TAT − τ ≤ now`, and
  moves the key's TAT to `max(TAT, now) + T`. So `burst` requests pass at
  once after a quiet spell, and then one every `T`. A refused request
  changes nothing, and waits `TAT − τ − now`.

  Times are monotonic microseconds, so a key's state never leaves the node
  that counts it. A key whose TAT is ahead of `now` (one that is being
  used) is moved by adding `T` to the cell (`:atomics.add_get/3`): every
  caller moves it once, none can lose a race, and the TAT it took is the
  sum less `T`. One the TAT refuses takes its `T` back, so for that
  instant a concurrent request can see the key one interval further on
  and be refused too, which errs towards refusing. A key whose TAT is in
  the past starts again at `now`, a compare-and-swap of the cell
  (`:atomics.compare_exchange/4`) retried when another process moved it
  in between. So concurrent callers of one key never pass more than the
  rate allows.

  Why the cell: as a row value written by `:ets.select_replace/2`, every
  request of one key queued on the row's lock and lost most races. Measured
  2026-12-01 with 18 schedulers checking one key at a rate never reached:
  8,100 checks a second where one key per scheduler made 4.4 million, and
  14 to 27% of them refused after sixteen lost races in a row.

  In a cluster each key is counted on one owner node (`check_owned/2`): the
  member the pipeline store's ring names (`PipelineHook.ring_owner/1`, which
  is `Pipelines.Store.Ring.owner/1`) for
  `{tenant_id, "caller_limits/" <> bucket, caller_key}`, asked with `:erpc`
  and 50 ms to answer. So the cluster as a whole admits the plan's rate
  while membership holds. An owner that does not answer in time, or cannot
  be reached, is marked unreachable for 5 seconds: the key is counted on
  this node meanwhile (each node then admits up to the rate on its own),
  and the fallback is logged once per owner per mark. An owner that answers
  after the timeout has still counted the request, so that request is
  counted twice, which errs towards refusing. A member that joins
  or leaves moves its share of the keys, which start at a full burst at
  their new owner. Without distribution every key is this node's.

  A key whose TAT is in the past is the same as no key, so the sweep every
  minute deletes those rows. A request that read a row's cell just before
  the sweep deleted it moves a cell no row holds any more: that request is
  not counted, on a key that had a full burst anyway.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.Proxy.Interceptors.PipelineHook

  @table :caller_limit_rate
  @unreachable :caller_limit_rate_unreachable
  @sweep_ms 60_000
  @max_attempts 16
  @never -(2 ** 63)
  @owner_timeout_ms 50
  @unreachable_ms 5_000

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
  Counts one request of `key` (`{tenant_id, bucket, caller_key}`) against
  `limit` on the node that owns it: `check_here/2` on this node when it is
  the owner or the owner is marked unreachable, else on the owner through
  `:erpc`, falling back to this node when it does not answer within
  #{@owner_timeout_ms} ms.
  """
  @spec check_owned({String.t(), String.t(), String.t()}, limit(), node() | nil) ::
          {:ok, state()} | {:refuse, pos_integer(), state()}
  def check_owned(key, limit, owner \\ nil) do
    case owner || owner(key) do
      here when here == node() -> check_here(key, limit)
      owner -> check_remote(owner, key, limit)
    end
  end

  @doc """
  The node that counts `key`'s rate when it is another one believed
  reachable, so that a check of it may wait up to the owner's timeout;
  nil when this node counts it.
  """
  @spec remote_owner({String.t(), String.t(), String.t()}) :: node() | nil
  def remote_owner(key) do
    owner = owner(key)
    if owner != node() and reachable?(owner), do: owner
  end

  @doc "The node that counts `key`'s rate."
  @spec owner({String.t(), String.t(), String.t()}) :: node()
  def owner({tenant_id, bucket, caller_key}),
    do: PipelineHook.ring_owner({tenant_id, "caller_limits/" <> bucket, caller_key})

  @doc false
  # The owner's side of `check_owned/2`, called through `:erpc`: counted at
  # this node's monotonic now, the only clock the key's state is kept in.
  @spec check_here(term(), limit()) :: {:ok, state()} | {:refuse, pos_integer(), state()}
  def check_here(key, limit), do: check(@table, key, limit, now())

  defp check_remote(owner, key, limit) do
    if reachable?(owner) do
      try do
        :erpc.call(owner, __MODULE__, :check_here, [key, limit], owner_timeout_ms())
      catch
        kind, reason ->
          fall_back(owner, {kind, reason})
          check_here(key, limit)
      end
    else
      check_here(key, limit)
    end
  end

  # 50 ms; the caller limits config's `:rate_owner_timeout_ms` changes it
  # (a test that needs a wait it can see).
  defp owner_timeout_ms do
    :alternera_proxy
    |> Application.get_env(:caller_limits, [])
    |> Keyword.get(:rate_owner_timeout_ms, @owner_timeout_ms)
  end

  # Marks `owner` unreachable for @unreachable_ms and logs it, once per
  # mark: of the requests that fail at the same time, the one whose write
  # set the mark logs.
  defp fall_back(owner, reason) do
    at = System.monotonic_time(:millisecond)

    marked? =
      case :ets.lookup(@unreachable, owner) do
        [] ->
          :ets.insert_new(@unreachable, {owner, at})

        [{^owner, old}] when at - old >= @unreachable_ms ->
          :ets.select_replace(@unreachable, [{{owner, old}, [], [{{{:const, owner}, at}}]}]) ==
            1

        _marked ->
          false
      end

    if marked? do
      Logger.warning(
        "[CallerLimits.Rate] the rate owner #{owner} did not answer " <>
          "(#{inspect(reason, limit: 5)}); counting its keys on this node for " <>
          "#{@unreachable_ms} ms"
      )
    end
  rescue
    # The table is the GenServer's; without it (before it started) there
    # is nothing to mark, and the fallback still counts here.
    ArgumentError -> :ok
  end

  @doc false
  # True unless `owner` was marked unreachable (`fall_back/2`) less than
  # @unreachable_ms ago: no mark, or an expired one, means try it again.
  @spec reachable?(node()) :: boolean()
  def reachable?(owner) do
    case :ets.lookup(@unreachable, owner) do
      [{^owner, at}] -> System.monotonic_time(:millisecond) - at >= @unreachable_ms
      [] -> true
    end
  rescue
    ArgumentError -> true
  end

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
    cell = cell(table, key)
    stored = :atomics.get(cell, 1)
    tat = max(stored, now)

    cond do
      tat - tolerance > now ->
        retry_us = tat - tolerance - now
        {:refuse, max(ceil_div(retry_us, 1000), 1), state(tat, now, interval, tolerance, burst)}

      stored >= now ->
        took(cell, :atomics.add_get(cell, 1, interval), interval, tolerance, burst, now)

      :atomics.compare_exchange(cell, 1, stored, tat + interval) == :ok ->
        {:ok, state(tat + interval, now, interval, tolerance, burst)}

      true ->
        retry(table, key, interval, tolerance, burst, now, attempts)
    end
  end

  # A key in use moved by `interval`: `new_tat` less it is the TAT this
  # request took, and one past the tolerance gives its interval back.
  defp took(cell, new_tat, interval, tolerance, burst, now) do
    if new_tat - interval - tolerance > now do
      :atomics.sub(cell, 1, interval)
      retry_us = new_tat - interval - tolerance - now
      tat = new_tat - interval
      {:refuse, max(ceil_div(retry_us, 1000), 1), state(tat, now, interval, tolerance, burst)}
    else
      {:ok, state(new_tat, now, interval, tolerance, burst)}
    end
  end

  defp retry(table, key, interval, tolerance, burst, now, attempts) when attempts > 1,
    do: attempt(table, key, interval, tolerance, burst, now, attempts - 1)

  # Sixteen lost races in a row: only a key whose TAT keeps falling behind
  # `now` races at all, so this is a key restarted by every caller at once.
  # Logged at debug: a caller flooding one key would otherwise write a
  # warning per request; the refusal itself is counted by `CallerLimits`.
  defp retry(_table, key, interval, tolerance, burst, now, _attempts) do
    Logger.debug("[CallerLimits.Rate] gave up on a contended key #{inspect(key)}")

    {:refuse, max(ceil_div(interval, 1000), 1),
     state(now + interval, now, interval, tolerance, burst)}
  end

  # The key's cell, made on its first request. A new cell holds the least
  # integer, a TAT before any `now`.
  defp cell(table, key) do
    case :ets.lookup(table, key) do
      [{^key, cell}] ->
        cell

      [] ->
        cell = :atomics.new(1, signed: true)
        :atomics.put(cell, 1, @never)

        if :ets.insert_new(table, {key, cell}),
          do: cell,
          else: :ets.lookup_element(table, key, 2)
    end
  end

  @doc "Each key of `table` with its TAT (`{key, tat}`), as the cells hold them now."
  @spec rows(:ets.table()) :: [{term(), integer()}]
  def rows(table \\ @table),
    do: for({key, cell} <- :ets.tab2list(table), do: {key, :atomics.get(cell, 1)})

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
  Drops the keys of `table` that `key_pattern` (an `:ets` match pattern,
  `:_` for any part) matches, inside ETS: a caller whose counts were reset
  starts with a full burst.
  """
  @spec forget(:ets.table(), term()) :: non_neg_integer()
  def forget(table \\ @table, key_pattern),
    do: :ets.select_delete(table, [{{key_pattern, :_}, [], [true]}])

  @doc """
  Deletes the rows of `table` whose TAT is before `now`: they hold a full
  burst. The TAT is in the row's array, out of reach of a match spec, so
  the sweep folds over the table one row at a time instead of copying it
  out whole.
  """
  @spec sweep(:ets.table(), integer()) :: non_neg_integer()
  def sweep(table \\ @table, now) do
    :ets.foldl(
      fn {_key, cell} = row, dropped ->
        if :atomics.get(cell, 1) < now and drop(table, row, now),
          do: dropped + 1,
          else: dropped
      end,
      0,
      table
    )
  end

  # Deletes a row the sweep read as lapsed. The row holds the same array
  # whatever its TAT, so the delete cannot tell a request counted since the
  # read; one that was moved the TAT to `now` or later, and that TAT is
  # carried into the key's new cell rather than lost with the old one.
  defp drop(table, {key, cell} = row, now) do
    :ets.delete_object(table, row)

    case :atomics.get(cell, 1) do
      late when late >= now -> raise_to(cell(table, key), late)
      _lapsed -> :ok
    end

    true
  end

  defp raise_to(cell, tat) do
    current = :atomics.get(cell, 1)

    cond do
      current >= tat -> :ok
      :atomics.compare_exchange(cell, 1, current, tat) == :ok -> :ok
      true -> raise_to(cell, tat)
    end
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

    :ets.new(@unreachable, [:named_table, :public, :set, write_concurrency: true])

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
