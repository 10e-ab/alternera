defmodule Alternera.Proxy.RecordingWatermark do
  @moduledoc """
  The watermark a recording buffer holds its producers at, shared by
  `WebSocketMessageBuffer`, `ExchangeBuffer`, `ConnectionBuffer` and
  `Pipelines.ExecutionBuffer`.

  A buffer's table is bounded by holding its producers, not by shedding
  rows (`docs/design/WS_RECORDER_DROP_RETHINK.md` §L4): a producer that finds the
  table above `high_water` calls the buffer's flusher and waits for its
  turn. After each batch of rows that has left the table the flusher lets
  as many producers go as there is room for under the mark, so a buffer at
  its mark admits rows at the rate the database takes them. Producers of
  tenants within their share (below) go first, and among equals the longest
  held. Nothing is shed; a row already in the table stays there, and the
  wait only keeps the producer from producing the next one. The producer is
  a process on the data plane (a relay, a connection process handing a row to the recorder,
  the exchange flusher queueing executions), so a held producer slows what
  feeds it: the peers' TCP windows fill, and the clients slow down to the
  rate the database takes rows at. While the database is away nothing
  drains, and the producers stay held until it returns.

  Held producers used to wait until the table was down to `low_water`, all
  of them together. With the marks at 100,000 and 50,000 rows that was
  2.6 to 5.6 seconds in which no client got an answer, then a burst that
  filled the table again; clients with a 5 second timeout gave up. One
  batch at a time the average wait is well under a second.

  The marks are node-wide, since the memory is, and a buffer that counts
  rows per tenant (`tenant_rows`) divides the room between them. A
  tenant's share is `high_water` divided by the tenants that have rows
  buffered. Above low water a producer whose tenant holds more than its
  share is held, for the reason `:tenant_share`, until the tenant is
  under its share again or the table is down to low water; a producer
  whose tenant is within its share is held only above high water, for the
  reason `:high_water`, until there is room under it. So one tenant's
  flood is held from low water while the other tenants keep recording, and
  a tenant alone, whose share is the whole high mark, sees the two marks
  and nothing else. When held producers are let go, a tenant that waits
  counts among those the mark is divided by, rows or not: its first row is
  what it waits to add. A buffer without a tenant table has the
  two marks only.

  While the database is away (`Proxy.RecordingOutage.down?/0`) a producer
  that would be held is treated by its tenant's `database_outage_policy`
  instead (`spec.policy`): `:hold` holds it as above; `:pass` and
  `:refuse` shed it, `hold/2` answers `:shed`, the row is counted against
  the tenant (`RecordingOutage.count_shed/2`) and the caller leaves it out
  of the table. Below the marks the policy never applies: a row the
  database will take when it returns is kept. A buffer whose rows have no
  tenant gives a policy that always holds.

  Each buffer gives a `spec/0`: its flusher's registered name (the process
  that answers held producers), its tables, its two marks as functions
  (read on every use, so a mark changed in the application environment
  applies at once), its outage policy as a function of the tenant and the
  kind of row it sheds, the telemetry event a hold emits and its log
  prefix.
  The flusher keeps the held producers in its state (`none_held/0`,
  `await/5`, `release/2`), counts rows per tenant down as they leave its table
  (`count_tenant_row/3`) and resets the counts when the table is empty
  (`resync_tenant_rows/1`); the producer counts its row up and holds
  (`hold/2`).
  """

  require Logger

  alias Alternera.Proxy.RecordingOutage

  @typedoc "Why a producer is held."
  @type reason :: :high_water | :tenant_share

  @typedoc "What a tenant's traffic does at the watermark while the database is away."
  @type policy :: :hold | :pass | :refuse

  @typedoc "A held producer: the call to answer, its tenant and its reason."
  @type waiter :: {GenServer.from(), term(), reason()}

  @typedoc """
  The held producers, newest first, and the episode they belong to: when
  its first producer was held and how many have been held since, nil when
  the table has been down to low water with nobody held.
  """
  @type held :: %{
          producers: [waiter()],
          episode: %{since: integer(), count: pos_integer()} | nil
        }

  @type spec :: %{
          flusher: module(),
          table: atom(),
          tenant_rows: atom() | nil,
          high_water: (-> pos_integer()),
          low_water: (-> pos_integer()),
          policy: (term() -> policy()),
          kind: atom(),
          event: [atom(), ...],
          label: String.t()
        }

  # How long a held producer waits before it asks again when the flusher
  # was not there to answer (it is restarting).
  @await_retry_ms 100

  # ── the producer's side ─────────────────────────────────────────────────

  @doc """
  Holds the calling process until the buffer has room, by the rules above.
  Below low water it costs one `:ets.info/2`; a hold emits `spec.event`
  with its `wait_ms` and `reason` once it ends. Waits for as long as it
  takes: the buffer table outlives the flusher, so when the flusher is not
  there (it is restarting) the rows are still buffered and the producer
  keeps waiting for the next one. An exit never reaches the producer.

  `:shed` instead of a wait when the database is away and the tenant's
  policy is not to hold (the moduledoc): the caller then leaves its row
  out, and the shed row is counted (`spec.event` carries `shed: true`). One
  that is held already when the outage is noticed gets that answer too
  (`release/2`): the first insert can wait ten seconds or more for a
  connection before it fails, and its flag is what tells an outage.

  A producer whose row is in the table while it waits gives `take_back`,
  which takes the row out and says whether it was still there. One that the
  flusher wrote meanwhile is recorded: it is not counted, and the answer is
  `:ok`.
  """
  @spec hold(spec(), term(), (-> boolean())) :: :ok | :shed
  def hold(spec, tenant, take_back \\ fn -> true end) do
    case reason_to_hold(spec, tenant) do
      nil ->
        :ok

      reason ->
        started = System.monotonic_time(:millisecond)

        answer =
          if shed?(spec, tenant),
            do: :shed,
            else: await_capacity(spec, tenant, reason, false)

        answer = if answer == :shed and not take_back.(), do: :ok, else: answer

        if answer == :shed, do: RecordingOutage.count_shed(tenant, spec.kind)

        :telemetry.execute(
          spec.event,
          %{wait_ms: System.monotonic_time(:millisecond) - started},
          %{reason: reason, shed: answer == :shed, tenant: tenant}
        )

        answer
    end
  end

  @doc """
  Why `hold/2` would hold a producer of `tenant` now, or nil when it would
  not: `:high_water` above the high mark, `:tenant_share` above low water
  for a tenant over its share.
  """
  @spec reason_to_hold(spec(), term()) :: reason() | nil
  def reason_to_hold(spec, tenant) do
    size = buffer_size(spec)

    cond do
      size <= spec.low_water.() ->
        nil

      size > spec.high_water.() ->
        :high_water

      spec.tenant_rows != nil and tenant_rows(spec, tenant) > tenant_share(spec) ->
        :tenant_share

      true ->
        nil
    end
  end

  @doc """
  Whether a producer of `tenant` that `hold/2` would hold now is shed
  instead: the database is away and the tenant's policy is `:pass` or
  `:refuse`. Reads the policy only when the database is away, so a
  reachable database costs the hot path one atomics read.
  """
  @spec shed?(spec(), term()) :: boolean()
  def shed?(spec, tenant), do: RecordingOutage.down?() and spec.policy.(tenant) != :hold

  @doc """
  Counts a tenant's buffered rows up or down (`step`) and answers the new
  count: the producer counts its row up as it queues it, the flusher down
  as the row leaves the table. A buffer without a tenant table, or one
  whose table is missing (a node that loaded this code without
  restarting), reads as zero, which leaves the node-wide marks in force
  alone.
  """
  #
  # A tenant's row holds an `:atomics` counter, not the count
  # (`tenant_counter/2`, as `Proxy.StreamBudget` keeps a tenant's streams):
  # every exchange of a tenant counted the one row up from its connection's
  # process and the flusher counted it down, and under load the schedulers
  # queued on the row's lock. A native sample of a load run with one busy
  # tenant had about 15 % of the schedulers' busy time waiting there
  # (`do_update_counter` under `write_lock_wait`). The row is written once
  # and read by every count; the count moves in the counter without a lock.
  @spec count_tenant_row(spec(), term(), integer()) :: integer()
  def count_tenant_row(%{tenant_rows: nil}, _tenant, _step), do: 0

  def count_tenant_row(%{tenant_rows: table}, tenant, step) do
    :atomics.add_get(tenant_counter(table, tenant), 1, step)
  rescue
    ArgumentError -> 0
  end

  @doc """
  The rows `table` (a buffer's `tenant_rows`) counts for `tenant`; zero for
  a tenant it has no count for, and for a table that is not there.
  """
  @spec tenant_row_count(atom(), term()) :: integer()
  def tenant_row_count(table, tenant) do
    case :ets.lookup(table, tenant) do
      [{_tenant, counter}] -> :atomics.get(counter, 1)
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @doc """
  Sets the rows `table` counts for `tenant`, for a test that puts a
  buffer's rows in place by hand.
  """
  @spec put_tenant_row_count(atom(), term(), integer()) :: :ok
  def put_tenant_row_count(table, tenant, count),
    do: :atomics.put(tenant_counter(table, tenant), 1, count)

  # The tenant's counter, made on its first row. Two first rows race to
  # make it: `insert_new` keeps one, and both use it.
  defp tenant_counter(table, tenant) do
    case :ets.lookup(table, tenant) do
      [{^tenant, counter}] ->
        counter

      [] ->
        counter = :atomics.new(1, signed: true)

        if :ets.insert_new(table, {tenant, counter}),
          do: counter,
          else: tenant_counter(table, tenant)
    end
  end

  defp await_capacity(spec, tenant, reason, logged?) do
    GenServer.call(spec.flusher, {:await_capacity, tenant, reason}, :infinity)
  catch
    :exit, exit_reason ->
      if not logged? do
        Logger.warning(
          "#{spec.label} the flusher did not answer a held producer " <>
            "(#{inspect(exit_reason)}); waiting for it to return"
        )
      end

      Process.sleep(@await_retry_ms)
      await_capacity(spec, tenant, reason, true)
  end

  # ── the flusher's side ──────────────────────────────────────────────────

  @doc "What a flusher starts with: no producer held."
  @spec none_held() :: held()
  def none_held, do: %{producers: [], episode: nil}

  @doc "How many producers are held now."
  @spec held_count(held()) :: non_neg_integer()
  def held_count(held), do: length(held.producers)

  @doc """
  A producer's `{:await_capacity, tenant, reason}` call, in the flusher's
  `handle_call/3`: answered at once when there is room and nobody is held
  before it, else kept in `held` for `release/2`.

  The first producer held is logged at warning level with the table's
  depth and the marks. A table at its mark holds and releases producers
  many times a second, so that is one episode with one warning, until
  `release/2` finds the table at low water with nobody held.
  """
  @spec await(spec(), held(), GenServer.from(), term(), reason()) ::
          {:reply, :ok, held()} | {:noreply, held()}
  def await(spec, held, from, tenant, reason) do
    # Behind producers already held it takes its turn: they waited longer.
    if held.producers == [] and room(spec, tenant, reason) > 0 do
      {:reply, :ok, held}
    else
      episode = count_held(spec, held.episode, tenant, reason)
      {:noreply, %{producers: [{from, tenant, reason} | held.producers], episode: episode}}
    end
  end

  defp count_held(spec, nil, tenant, reason) do
    Logger.warning(
      "#{spec.label} #{buffer_size(spec)} rows buffered (high-water mark " <>
        "#{spec.high_water.()}, low #{spec.low_water.()}): holding producers that " <>
        "record (first held for #{reason}, tenant #{inspect(tenant)})"
    )

    %{since: System.monotonic_time(:millisecond), count: 1}
  end

  defp count_held(_spec, episode, _tenant, _reason), do: %{episode | count: episode.count + 1}

  @doc """
  Answers the held producers there is room for, those of tenants within
  their share first and then the longest held, and returns the ones still
  held; the flusher calls it whenever rows have left the table. A producer let go has yet to add its row, so two calls
  close together can count the same room twice: the table passes its mark
  by the rows on their way, a few hundred of 100,000 at 20,000 requests a
  second, and the next calls find less room. With the database away, those
  whose tenant does not hold traffic are let go with `:shed` first. Logs at info level when the episode ends: nobody is held
  and the table is down to low water.
  """
  @spec release(spec(), held()) :: held()
  def release(_spec, %{producers: [], episode: nil} = held), do: held

  def release(spec, held) do
    {shed, producers} =
      if RecordingOutage.down?(),
        do: Enum.split_with(held.producers, fn {_from, tenant, _} -> shed?(spec, tenant) end),
        else: {[], held.producers}

    reply(shed, :shed)
    {released, producers} = split_producers(spec, producers)
    reply(released, :ok)

    if producers == [] and at_low_water?(spec) do
      log_episode_end(spec, held.episode)
      none_held()
    else
      %{held | producers: producers}
    end
  end

  defp reply(producers, answer),
    do: Enum.each(producers, fn {from, _tenant, _reason} -> GenServer.reply(from, answer) end)

  defp log_episode_end(spec, episode) do
    Logger.info(
      "#{spec.label} drained to #{buffer_size(spec)} rows: no producer is held " <>
        "(#{episode.count} holds in #{System.monotonic_time(:millisecond) - episode.since} ms)"
    )
  end

  @doc """
  Resets the per-tenant counts when the buffer is empty. The counts are
  kept beside the rows, not derived from them, so anything that removes a
  row without counting it down leaves them off; an empty buffer is the
  moment every count is known to be zero.
  """
  @spec resync_tenant_rows(spec()) :: :ok
  def resync_tenant_rows(%{tenant_rows: nil}), do: :ok

  def resync_tenant_rows(spec) do
    if buffer_size(spec) == 0 and :ets.info(spec.tenant_rows, :size) not in [0, :undefined] do
      # The counters are set to zero, and the rows that hold them kept: a
      # producer that has read its tenant's counter counts into the one the
      # next reader finds, which a deleted row's would not be.
      :ets.foldl(
        fn {_tenant, counter}, :ok -> :atomics.put(counter, 1, 0) end,
        :ok,
        spec.tenant_rows
      )
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  # Which held producers go on, as many as there is room for: each is about
  # to add one row, so letting them all go for one free place would put the
  # table past its mark again. First those whose tenant is within its share,
  # then those the share does not hold back, the longest held first in both
  # turns. In one turn a flooding tenant would take every free place, being
  # most of those that wait, and keep the other tenants behind it. The
  # producers come newest first, and so do those still held.
  defp split_producers(_spec, []), do: {[], []}

  defp split_producers(spec, producers) do
    share = waiting_share(spec, producers)
    low? = at_low_water?(spec)
    room = room(spec, nil, :high_water)

    {first, waiting, {room, _rows}} =
      take_producers(producers, {room, %{}}, fn {_from, tenant, _reason}, {room, rows} ->
        count = Map.get_lazy(rows, tenant, fn -> tenant_rows(spec, tenant) end)

        if room > 0 and count < share,
          do: {true, {room - 1, Map.put(rows, tenant, count + 1)}},
          else: {false, {room, Map.put(rows, tenant, count)}}
      end)

    {then, held, _room} =
      take_producers(waiting, room, fn {_from, _tenant, reason}, room ->
        if room > 0 and (low? or reason == :high_water),
          do: {true, room - 1},
          else: {false, room}
      end)

    {first ++ then, held}
  end

  # The producers `take?` picks, asked from the longest held on, and the rest
  # in the order they came in.
  defp take_producers(producers, acc, take?) do
    {taken, {left, acc}} =
      producers
      |> Enum.reverse()
      |> Enum.flat_map_reduce({[], acc}, fn producer, {left, acc} ->
        case take?.(producer, acc) do
          {true, acc} -> {[producer], {left, acc}}
          {false, acc} -> {[], {[producer | left], acc}}
        end
      end)

    {taken, left, acc}
  end

  # How many more rows the reason leaves room for: up to the high mark, and
  # for a tenant held for its share also up to that share, which does not
  # apply at low water or below.
  defp room(spec, _tenant, :high_water), do: spec.high_water.() - buffer_size(spec)

  defp room(spec, tenant, :tenant_share) do
    high_room = room(spec, tenant, :high_water)

    if at_low_water?(spec),
      do: high_room,
      else: min(high_room, tenant_share(spec) - tenant_rows(spec, tenant))
  end

  @doc "Whether the buffer holds more rows than its low mark."
  @spec above_low_water?(spec()) :: boolean()
  def above_low_water?(spec), do: not at_low_water?(spec)

  @doc "How many rows the buffer's table holds."
  @spec size(spec()) :: non_neg_integer()
  def size(spec), do: buffer_size(spec)

  @doc "The tenants whose producers are held now."
  @spec held_tenants(held()) :: [term()]
  def held_tenants(held),
    do: held.producers |> Enum.map(fn {_from, tenant, _reason} -> tenant end) |> Enum.uniq()

  defp at_low_water?(spec), do: buffer_size(spec) <= spec.low_water.()

  # A tenant's share of the high mark: the mark divided by the tenants that
  # have rows buffered. One row per tenant, so the scan is short, and it
  # runs only above low water.
  # `more`: tenants to count beside them.
  defp tenant_share(spec, more \\ 0)
  defp tenant_share(%{tenant_rows: nil} = spec, _more), do: spec.high_water.()

  defp tenant_share(spec, more) do
    tenants =
      :ets.foldl(
        fn {_tenant, counter}, tenants ->
          if :atomics.get(counter, 1) > 0, do: tenants + 1, else: tenants
        end,
        more,
        spec.tenant_rows
      )

    div(spec.high_water.(), max(tenants, 1))
  rescue
    ArgumentError -> spec.high_water.()
  end

  # The share when producers are let go: a tenant that waits to add its first
  # row counts too. Without it a flooding tenant alone in the table has the
  # whole mark for its share, and goes before the one it keeps waiting.
  defp waiting_share(%{tenant_rows: nil} = spec, _producers), do: tenant_share(spec)

  defp waiting_share(spec, producers) do
    waiting =
      producers
      |> Enum.uniq_by(fn {_from, tenant, _reason} -> tenant end)
      |> Enum.count(fn {_from, tenant, _reason} -> tenant_rows(spec, tenant) <= 0 end)

    tenant_share(spec, waiting)
  end

  defp tenant_rows(%{tenant_rows: nil}, _tenant), do: 0

  defp tenant_rows(spec, tenant), do: tenant_row_count(spec.tenant_rows, tenant)

  # `:ets.info/2` answers `:undefined` for a missing table; read as empty, so
  # a producer is never held on a table that is not there.
  defp buffer_size(spec) do
    case :ets.info(spec.table, :size) do
      size when is_integer(size) -> size
      _missing -> 0
    end
  end
end
