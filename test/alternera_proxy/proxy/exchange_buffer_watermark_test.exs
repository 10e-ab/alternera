defmodule AlterneraProxy.Proxy.ExchangeBufferWatermarkTest do
  @moduledoc """
  The exchange buffer's watermark (`Proxy.RecordingWatermark`): a
  connection process about to hand an exchange to the recorder
  (`ExchangeBuffer.hold_producer/1`) waits, above high water, until the
  drain has brought the table down to low water. The row it is about to
  produce is not in the table yet, so the wait holds the connection, not
  the recording task; a queued row counts for its tenant, and the room
  between the marks is divided per tenant as the message buffer's is.
  """
  # async: false — a named flusher, shared tables and the marks in the
  # application environment, all global.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.ExchangeBuffer
  alias AlterneraProxy.Proxy.RecordingWatermark

  @table :exchange_buffer
  @tenant_rows :exchange_buffer_tenant_rows

  setup do
    previous = Application.get_env(:alternera_proxy, :exchange_buffer, [])

    Application.put_env(
      :alternera_proxy,
      :exchange_buffer,
      Keyword.merge(previous, high_water_rows: 3, low_water_rows: 1)
    )

    on_exit(fn ->
      Application.put_env(:alternera_proxy, :exchange_buffer, previous)
      :ets.delete_all_objects(@table)
      :ets.delete_all_objects(@tenant_rows)
    end)

    :ets.delete_all_objects(@table)
    :ets.delete_all_objects(@tenant_rows)

    # The buffer under test is one this test started, with a flush interval
    # long enough that only the test's own `:flush_tick` drains it.
    pid = start_supervised!({ExchangeBuffer, flush_interval: 60_000})
    await_first_pass(pid)
    %{pid: pid}
  end

  test "a producer below high water is not held" do
    fill(3)

    assert Task.await(Task.async(fn -> ExchangeBuffer.hold_producer("tenant-a") end), 1_000) ==
             :ok
  end

  test "a producer above high water waits until the drain reaches low water", %{pid: pid} do
    fill(4)
    producer = blocked_producer("tenant-a")

    # Below high water but above low water: still held.
    drop_fillers(2)
    drain(pid)
    assert :ets.info(@table, :size) == 2
    refute Task.yield(producer, 150)

    # At low water the producer is let go.
    drop_fillers(1)
    drain(pid)
    assert Task.await(producer, 1_000) == :ok
  end

  test "a queued row counts for its tenant, and an empty buffer resets the counts", %{pid: pid} do
    assert :ok = ExchangeBuffer.record_exchange_async(%{id: make_ref()}, %{tenant_id: "t-1"}, [])
    assert :ok = ExchangeBuffer.record_exchange_async(%{id: make_ref()}, %{tenant_id: "t-1"}, [])
    assert RecordingWatermark.tenant_row_count(@tenant_rows, "t-1") == 2

    drain(pid)
    assert RecordingWatermark.tenant_row_count(@tenant_rows, "t-1") == 0
  end

  test "stats/0 reports the held producers" do
    fill(4)
    _producer = blocked_producer("tenant-a")
    assert %{held_producers: 1} = ExchangeBuffer.stats()
  end

  describe "the tenant share" do
    setup do
      previous = Application.get_env(:alternera_proxy, :exchange_buffer, [])

      Application.put_env(
        :alternera_proxy,
        :exchange_buffer,
        Keyword.merge(previous, high_water_rows: 6, low_water_rows: 2)
      )

      :ok
    end

    test "a tenant above its share is held from low water, the others are not", %{pid: pid} do
      # Two tenants have rows buffered, so the share is three each.
      put_tenant_rows("tenant-a", 4)
      put_tenant_rows("tenant-b", 1)

      producer = blocked_producer("tenant-a")

      # Tenant B is within its share and under high water: not held.
      assert Task.await(Task.async(fn -> ExchangeBuffer.hold_producer("tenant-b") end), 1_000) ==
               :ok

      # A is let go once the drain has taken it down to half its share.
      put_tenant_rows("tenant-a", 1)
      drain(pid)
      assert Task.await(producer, 1_000) == :ok
    end
  end

  # ── helpers ────────────────────────────────────────────────────────────

  # The first pass is scheduled at once (`schedule_flush(0)`) and runs when
  # its message arrives, which can be after the test's rows are in: waiting
  # for the idle timer it leaves behind makes the next pass the test's.
  defp await_first_pass(pid, turns \\ 200) do
    case Process.read_timer(:sys.get_state(pid).flush_timer) do
      left when is_integer(left) and left > 10_000 ->
        :ok

      _not_yet when turns > 0 ->
        Process.sleep(10)
        await_first_pass(pid, turns - 1)

      _not_yet ->
        flunk("the flusher's first pass did not run")
    end
  end

  # Rows the drain leaves in place: it skips anything that is not a buffered
  # exchange, so they hold the depth without reaching the database.
  defp fill(count) do
    for _ <- 1..count, do: :ets.insert(@table, {{:filler, make_ref()}, :filler})
    :ok
  end

  defp drop_fillers(count) do
    @table
    |> :ets.match({{:filler, :"$1"}, :filler})
    |> Enum.take(count)
    |> Enum.each(fn [ref] -> :ets.delete(@table, {:filler, ref}) end)
  end

  # `count` rows buffered for `tenant`: fillers the drain leaves in place,
  # and the per-tenant count the buffer keeps beside its rows.
  defp put_tenant_rows(tenant, count) do
    @table
    |> :ets.match({{:filler, tenant, :"$1"}, :filler})
    |> Enum.each(fn [ref] -> :ets.delete(@table, {:filler, tenant, ref}) end)

    for _ <- 1..count//1, do: :ets.insert(@table, {{:filler, tenant, make_ref()}, :filler})
    RecordingWatermark.put_tenant_row_count(@tenant_rows, tenant, count)
    :ok
  end

  defp blocked_producer(tenant) do
    producer = Task.async(fn -> ExchangeBuffer.hold_producer(tenant) end)
    refute Task.yield(producer, 150), "the producer of #{tenant} was not held"
    producer
  end

  # A drain pass. The rows producers queued in the test are removed first,
  # as rows that have landed: their records are not ones the database takes.
  defp drain(pid) do
    :ets.match_delete(@table, {:_, {:_, :_, :_, :_}})
    send(pid, :flush_tick)
    _ = :sys.get_state(pid)
  end
end
