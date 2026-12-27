defmodule Alternera.Proxy.RecordingWatermark do
  @moduledoc """
  The watermark a recording buffer holds its producers at, shared by
  `WebSocketMessageBuffer`, `ExchangeBuffer` and `Pipelines.ExecutionBuffer`.

  A buffer's table is bounded by holding its producers, not by shedding
  rows (`docs/design/WS_RECORDER_DROP_RETHINK.md` §L4): a producer that finds the
  table above `high_water` calls the buffer's flusher and waits until a
  drain pass has brought the table down to `low_water`. Nothing is shed; a
  row already in the table stays there, and the wait only keeps the
  producer from producing the next one. The producer is a process on the
  data plane (a relay, a connection process handing a row to the recorder,
  the exchange flusher queueing executions), so a held producer slows what
  feeds it: the peers' TCP windows fill, and the clients slow down to the
  rate the database takes rows at. While the database is away nothing
  drains, and the producers stay held until it returns.

  The marks are node-wide, since the memory is, and a buffer that counts
  rows per tenant (`tenant_rows`) divides the room between them. A
  tenant's share is `high_water` divided by the tenants that have rows
  buffered. Above low water a producer whose tenant holds more than its
  share is held, for the reason `:tenant_share`, until the drain has
  brought the tenant down to half its share or the table down to low
  water; a producer whose tenant is within its share is held only above
  high water, for the reason `:high_water`, until low water. So one
  tenant's flood is held at low water while the other tenants keep
  recording, and a tenant alone, whose share is the whole high mark, sees
  the two marks and nothing else. A buffer without a tenant table has the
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
  The flusher keeps the held producers in its state (`await/5`,
  `release/2`), counts rows per tenant down as they leave its table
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
  out, and the shed row is counted (`spec.event` carries `shed: true`).
  """
  @spec hold(spec(), term()) :: :ok | :shed
  def hold(spec, tenant) do
    case reason_to_hold(spec, tenant) do
      nil ->
        :ok

      reason ->
        if shed?(spec, tenant) do
          RecordingOutage.count_shed(tenant, spec.kind)

          :telemetry.execute(spec.event, %{wait_ms: 0}, %{
            reason: reason,
            shed: true,
            tenant: tenant
          })

          :shed
        else
          wait(spec, tenant, reason)
        end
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

  defp wait(spec, tenant, reason) do
    started = System.monotonic_time(:millisecond)
    await_capacity(spec, tenant, reason, false)

    :telemetry.execute(
      spec.event,
      %{wait_ms: System.monotonic_time(:millisecond) - started},
      %{reason: reason, shed: false, tenant: tenant}
    )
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

  @doc """
  A producer's `{:await_capacity, tenant, reason}` call, in the flusher's
  `handle_call/3`: answered at once when the reason no longer holds, else
  kept in `waiters` for `release/2` after the drain pass that ends it. The
  first producer held is logged at warning level with the table's depth
  and the marks.
  """
  @spec await(spec(), [waiter()], GenServer.from(), term(), reason()) ::
          {:reply, :ok, [waiter()]} | {:noreply, [waiter()]}
  def await(spec, waiters, from, tenant, reason) do
    if may_resume?(spec, tenant, reason) do
      {:reply, :ok, waiters}
    else
      if waiters == [] do
        Logger.warning(
          "#{spec.label} #{buffer_size(spec)} rows buffered (high-water mark " <>
            "#{spec.high_water.()}, low #{spec.low_water.()}): holding producers that " <>
            "record (first held for #{reason}, tenant #{inspect(tenant)})"
        )
      end

      {:noreply, [{from, tenant, reason} | waiters]}
    end
  end

  @doc """
  Answers every held producer whose reason no longer holds and returns
  the ones still held; the flusher calls it after each drain pass. Logs
  at info level when the last held producer goes.
  """
  @spec release(spec(), [waiter()]) :: [waiter()]
  def release(_spec, []), do: []

  def release(spec, waiters) do
    {released, held} =
      Enum.split_with(waiters, fn {_from, tenant, reason} ->
        may_resume?(spec, tenant, reason)
      end)

    Enum.each(released, fn {from, _tenant, _reason} -> GenServer.reply(from, :ok) end)

    if released != [] and held == [] do
      Logger.info("#{spec.label} drained to #{buffer_size(spec)} rows: no producer is held")
    end

    held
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

  # When a held producer goes on. Both reasons end at low water. A tenant
  # held for its share also goes on once it is down at half of it, with the
  # table under the high mark; the half is what keeps a tenant at the edge
  # of its share from being held again on its next row.
  defp may_resume?(spec, _tenant, :high_water), do: at_low_water?(spec)

  defp may_resume?(spec, tenant, :tenant_share) do
    at_low_water?(spec) or
      (buffer_size(spec) <= spec.high_water.() and
         tenant_rows(spec, tenant) <= div(tenant_share(spec), 2))
  end

  defp at_low_water?(spec), do: buffer_size(spec) <= spec.low_water.()

  # A tenant's share of the high mark: the mark divided by the tenants that
  # have rows buffered. One row per tenant, so the scan is short, and it
  # runs only above low water.
  defp tenant_share(%{tenant_rows: nil} = spec), do: spec.high_water.()

  defp tenant_share(spec) do
    tenants =
      :ets.foldl(
        fn {_tenant, counter}, tenants ->
          if :atomics.get(counter, 1) > 0, do: tenants + 1, else: tenants
        end,
        0,
        spec.tenant_rows
      )

    div(spec.high_water.(), max(tenants, 1))
  rescue
    ArgumentError -> spec.high_water.()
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
