defmodule Alternera.Proxy.ExchangeBufferDrainTest do
  @moduledoc """
  The exchange buffer's drain has no barrier: each chunk's task is waited
  for by message, so a slow or crashed chunk keeps neither the other rows
  from the database nor a held producer from going on. A chunk the database
  rejects is salvaged in its task, and a drain that is waited for tries every
  row.

  A chunk is made slow or made to crash in a `[:exchange_buffer, :insert]`
  telemetry handler, which runs in the chunk's task after its rows are in.
  """
  # async: false — a named flusher, a shared table, the marks in the
  # application environment and the shared sandbox the flush tasks write
  # through, all global.
  use Alternera.DataCase, async: false

  @moduletag :use_traffic_repo

  import Alternera.TestHelpers, only: [create_tenant: 1, assert_eventually: 2]
  import Ecto.Query

  alias Alternera.Proxy.ExchangeBuffer
  alias Alternera.TrafficRepo

  @table :exchange_buffer

  setup do
    previous = Application.get_env(:alternera, :exchange_buffer, [])
    :ets.delete_all_objects(@table)

    on_exit(fn ->
      Application.put_env(:alternera, :exchange_buffer, previous)
      :ets.delete_all_objects(@table)
      :ets.delete_all_objects(:exchange_buffer_tenant_rows)
    end)

    %{tenant: create_tenant(%{}), previous: previous}
  end

  test "rows that arrive behind a slow chunk are written while it runs", %{tenant: tenant} do
    slow = stop_first_chunk()
    first = buffer(tenant, 1)
    start_buffer(flush_batch_size: 1, flush_concurrency: 2)
    assert_receive {:stopped, ^slow, task}, 5_000

    rest = buffer(tenant, 5)
    assert_eventually(fn -> assert stored(rest) == 5 end, timeout: 5_000)
    assert Process.alive?(task), "the slow chunk ended before the others were written"

    send(task, :go_on)
    assert {:ok, _count} = ExchangeBuffer.flush()
    assert stored(first ++ rest) == 6
    assert :ets.info(@table, :size) == 0
  end

  test "a held producer goes on when any chunk makes room, not after the slowest", context do
    Application.put_env(
      :alternera,
      :exchange_buffer,
      Keyword.merge(context.previous, high_water_rows: 3, low_water_rows: 0)
    )

    slow = stop_first_chunk()
    buffer(context.tenant, 1)
    pid = start_buffer(flush_batch_size: 1, flush_concurrency: 2)
    assert_receive {:stopped, ^slow, task}, 5_000

    # The flusher takes no message while the producer comes to be held.
    :sys.suspend(pid)
    buffer(context.tenant, 5)
    producer = Task.async(fn -> ExchangeBuffer.hold_producer(context.tenant.id) end)
    refute Task.yield(producer, 150), "the producer was not held"
    :sys.resume(pid)

    assert Task.await(producer, 5_000) == :ok
    assert Process.alive?(task), "the producer waited for the slow chunk"
    send(task, :go_on)
  end

  test "a crashed chunk takes no other with it, and the flusher goes on", %{tenant: tenant} do
    pid = start_buffer(flush_batch_size: 1, flush_concurrency: 2)
    crash_first_chunk()
    ids = buffer(tenant, 4)

    assert_receive :crashed, 5_000
    assert_eventually(fn -> assert stored(ids) == 4 end, timeout: 5_000)
    assert Process.whereis(ExchangeBuffer) == pid
  end

  test "a batch with a rejected row is salvaged in its task, whatever a row raises",
       %{tenant: tenant} do
    on_quarantine(fn test -> send(test, {:quarantined_in, self()}) end)
    good = buffer(tenant, 2)
    buffer(tenant, 1, record: %{method: nil})
    # Its post-insert work raises.
    broken = buffer(tenant, 1, opts: [test_result: %{}])

    pid = start_buffer(flush_batch_size: 10)
    assert_receive {:quarantined_in, task}, 5_000
    assert task != pid

    assert_eventually(fn -> assert :ets.info(@table, :size) == 0 end, timeout: 10_000)
    assert stored(good ++ broken) == 3
    assert Process.whereis(ExchangeBuffer) == pid
    assert %{held_producers: 0} = ExchangeBuffer.stats()
  end

  test "a drain tries the rows that came during a pass that saved nothing", %{tenant: tenant} do
    on_quarantine(fn test ->
      send(test, {:quarantining, self()})

      receive do
        :go_on -> :ok
      after
        10_000 -> :ok
      end
    end)

    buffer(tenant, 1, record: %{method: nil})
    # No tick picks the later rows, and they are too few for a full batch.
    pid = start_buffer(flush_batch_size: 10, flush_interval: 60_000)
    assert_receive {:quarantining, task}, 5_000
    later = buffer(tenant, 3)

    # The call is in the flusher's mailbox before the chunk's answer.
    ref = make_ref()
    send(pid, {:"$gen_call", {self(), ref}, :flush})
    send(task, :go_on)

    assert_receive {^ref, {:ok, 3}}, 5_000
    assert stored(later) == 3
  end

  test "rows with large bodies go in statements of a bounded size", %{tenant: tenant} do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:alternera, :exchange_buffer, :insert],
      fn _event, %{count: count}, _metadata, _config -> send(test, {:statement, count}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    # 5 MiB each: two fit in 12.5 MiB. The last is over the limit by itself.
    body = String.duplicate("x", 5 * 1024 * 1024)
    ids = buffer(tenant, 4, record: %{request_text_body: body})
    large = buffer(tenant, 1, record: %{request_text_body: body <> body <> body})

    start_buffer(flush_batch_size: 10)
    assert_eventually(fn -> assert stored(ids ++ large) == 5 end, timeout: 20_000)
    assert {:ok, 0} = ExchangeBuffer.flush()

    counts = statements()
    assert Enum.sum(counts) == 5
    assert Enum.max(counts) <= 2
  end

  test "a batch of twenty goes with COPY, and one of its rows can still be rejected",
       %{tenant: tenant} do
    on_quarantine(fn test -> send(test, :quarantined) end)
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:alternera, :traffic_repo, :query],
      fn _event, _measurements, %{query: query}, _config ->
        if query =~ "COPY", do: send(test, :copied)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    few = buffer(tenant, 19)
    start_buffer(flush_batch_size: 50, flush_interval: 60_000)
    assert {:ok, 19} = ExchangeBuffer.flush()
    refute_received :copied

    many = buffer(tenant, 20)
    assert {:ok, 20} = ExchangeBuffer.flush()
    assert_received :copied
    assert stored(few ++ many) == 39

    good = buffer(tenant, 24)
    buffer(tenant, 1, record: %{method: nil})
    assert {:ok, _count} = ExchangeBuffer.flush()
    assert_received :quarantined
    assert stored(good) == 24
    assert :ets.info(@table, :size) == 0
  end

  # ── helpers ────────────────────────────────────────────────────────────

  defp start_buffer(opts),
    do: start_supervised!({ExchangeBuffer, Keyword.merge([flush_interval: 10], opts)})

  defp statements(acc \\ []) do
    receive do
      {:statement, count} -> statements([count | acc])
    after
      0 -> acc
    end
  end

  # Runs `fun` with the test's pid where a poison row is quarantined.
  defp on_quarantine(fun) do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:alternera, :exchange_buffer, :error],
      fn _event, _measurements, metadata, _config ->
        if metadata.error_type == :poison_row_quarantined, do: fun.(test)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # The first chunk to land stops in its task until it is sent `:go_on`.
  defp stop_first_chunk do
    test = self()
    ref = make_ref()

    on_first_chunk(fn ->
      send(test, {:stopped, ref, self()})

      receive do
        :go_on -> :ok
      after
        10_000 -> :ok
      end
    end)

    ref
  end

  # The process is killed: a raise in a telemetry handler is caught.
  defp crash_first_chunk do
    test = self()

    on_first_chunk(fn ->
      send(test, :crashed)
      Process.exit(self(), :kill)
    end)
  end

  defp on_first_chunk(fun) do
    first = :atomics.new(1, [])
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:alternera, :exchange_buffer, :insert],
      fn _event, _measurements, _metadata, _config ->
        if :atomics.add_get(first, 1, 1) == 1, do: fun.()
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  # Old enough not to be broadcast as news (`StreamBuffer.fresh?/1`).
  # `record:` changes the row's columns, `opts:` goes with it to the buffer.
  defp buffer(tenant, count, changes \\ []) do
    at = DateTime.add(DateTime.utc_now(), -3_600)

    for _ <- 1..count do
      id = Uniq.UUID.uuid7()

      record = %{
        id: Ecto.UUID.dump!(id),
        tenant_id: Ecto.UUID.dump!(tenant.id),
        method: "GET",
        url: "https://api.example.com/x",
        status_code: 200,
        request_headers: %{},
        response_headers: %{},
        query_params: %{},
        requested_at: at,
        responded_at: at,
        created_at: at,
        direction: "forward"
      }

      exchange = %{id: id, tenant_id: tenant.id, requested_at: at, responded_at: at}
      record = Map.merge(record, Keyword.get(changes, :record, %{}))

      :ok =
        ExchangeBuffer.record_exchange_async(record, exchange, Keyword.get(changes, :opts, []))

      id
    end
  end

  defp stored(ids) do
    TrafficRepo.one(
      from(e in "http_exchanges",
        where: e.id in type(^ids, {:array, :binary_id}),
        select: count()
      )
    )
  end
end
