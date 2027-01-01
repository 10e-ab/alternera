defmodule Alternera.Proxy.WebSocketMessageBufferWatermarkTest do
  @moduledoc """
  The message buffer's watermark (`docs/design/WS_RECORDER_DROP_RETHINK.md` §L4): a
  producer that finds the buffer above high water waits until the drain has
  made room for it under the mark. The producer is the relay process, so a
  waiting producer is a relay that has stopped reading its sockets. Nothing
  is shed: the row is in the table before the wait starts.
  """
  # async: false — replaces the app-supervised buffer and sets its marks in
  # the application environment, both of which are global.
  use ExUnit.Case, async: false

  alias Alternera.Proxy.RecordingAndCleanupSupervisor
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RecordingWatermark
  alias Alternera.Proxy.WebSocketMessageBuffer

  @table :websocket_message_buffer
  @tenant_rows :websocket_message_buffer_tenant_rows

  setup do
    # The buffer under test is one this test started, with a flush interval
    # long enough that only the test's own `:flush_tick` drains it.
    :ok = Supervisor.terminate_child(RecordingAndCleanupSupervisor, WebSocketMessageBuffer)
    previous = Application.get_env(:alternera, :websocket_message_buffer, [])

    Application.put_env(
      :alternera,
      :websocket_message_buffer,
      Keyword.merge(previous, high_water_rows: 3, low_water_rows: 1)
    )

    on_exit(fn ->
      if pid = Process.whereis(WebSocketMessageBuffer), do: stop(pid)
      :ets.delete_all_objects(@table)
      :ets.delete_all_objects(@tenant_rows)
      Application.put_env(:alternera, :websocket_message_buffer, previous)
      Supervisor.restart_child(RecordingAndCleanupSupervisor, WebSocketMessageBuffer)
    end)

    :ets.delete_all_objects(@table)
    :ets.delete_all_objects(@tenant_rows)
    %{pid: start_buffer()}
  end

  test "a producer below high water is not held", %{pid: _pid} do
    fill(2)

    assert :ok = WebSocketMessageBuffer.record_message_async(%{id: make_ref()}, %{})
    assert :ets.info(@table, :size) == 3
  end

  test "a producer above high water waits until the drain has made room", %{pid: pid} do
    fill(3)
    {producer, row_id} = blocked_producer()

    # The row is buffered before the producer waits: waiting sheds nothing.
    assert :ets.member(@table, row_id)

    # At high water there is no room for one more row: still held.
    :ets.delete(@table, row_id)
    drain(pid)
    assert :ets.info(@table, :size) == 3
    refute Task.yield(producer, 150)

    # One row under it the producer is let go, above low water.
    drop_fillers(1)
    drain(pid)
    assert Task.await(producer, 1_000) == :ok
  end

  test "a producer survives the buffer restarting under it", %{pid: pid} do
    fill(3)
    {producer, row_id} = blocked_producer()

    stop(pid)
    refute Task.yield(producer, 150)

    :ets.delete(@table, row_id)
    drop_fillers(3)
    _pid = start_buffer()

    assert Task.await(producer, 2_000) == :ok
  end

  # The row is in the table before the wait, so a pass may write it first.
  test "a producer let go in an outage is not shed when its row was written", %{pid: pid} do
    tenant = Ecto.UUID.generate()

    spec = %{
      table: @table,
      tenant_rows: @tenant_rows,
      high_water: fn -> 3 end,
      low_water: fn -> 1 end,
      policy: fn _tenant -> :pass end,
      label: "[WebSocketMessageBufferWatermarkTest]"
    }

    :ets.delete_all_objects(:recording_outage_shed)

    on_exit(fn ->
      :ets.delete_all_objects(:recording_outage_shed)
      RecordingOutage.database_up()
    end)

    for written? <- [true, false] do
      :ets.delete_all_objects(@table)
      fill(3)
      RecordingWatermark.put_tenant_row_count(@tenant_rows, tenant, 0)
      {producer, row_id} = blocked_producer(tenant)

      # What the flusher does with a row it has written, and then with a
      # chunk that found the database away.
      if written? do
        :ets.delete(@table, row_id)
        RecordingWatermark.count_tenant_row(spec, tenant, -1)
      end

      :sys.replace_state(pid, fn state ->
        RecordingOutage.database_down(%RuntimeError{message: "away"})
        held = RecordingWatermark.release(spec, state.waiters)
        %{state | waiters: held}
      end)

      assert Task.await(producer, 1_000) == :ok
      refute :ets.member(@table, row_id)
      assert RecordingWatermark.tenant_row_count(@tenant_rows, tenant) == 0

      expected = if written?, do: %{}, else: %{{tenant, :messages} => 1}
      assert RecordingOutage.shed_counts() == expected
      :ets.delete_all_objects(:recording_outage_shed)
      RecordingOutage.database_up()
    end
  end

  # The marks are node-wide and the buffer is shared, so between the two
  # marks the room belongs to the tenants that are within their share of the
  # high mark (the high mark divided by the tenants with rows buffered). A
  # tenant above its share is held from low water; the others are held, as
  # before, from high water.
  describe "the tenant share" do
    setup do
      previous = Application.get_env(:alternera, :websocket_message_buffer, [])

      Application.put_env(
        :alternera,
        :websocket_message_buffer,
        Keyword.merge(previous, high_water_rows: 6, low_water_rows: 2)
      )

      :ok
    end

    test "a tenant alone is held only at high water" do
      put_tenant_rows("tenant-a", 5)

      assert :ok = record_as("tenant-a")
      assert :ets.info(@table, :size) == 6
    end

    test "a tenant above its share is held from low water, the others are not", %{pid: pid} do
      # Two tenants have rows buffered, so the share is three each.
      put_tenant_rows("tenant-a", 3)
      put_tenant_rows("tenant-b", 1)

      {producer, row_id} = blocked_producer("tenant-a")

      # Tenant B is within its share and under high water: not held.
      assert :ok = record_as("tenant-b")

      # A is let go once the drain has taken it under its share.
      :ets.delete(@table, row_id)
      put_tenant_rows("tenant-a", 2)
      drain(pid)
      assert Task.await(producer, 1_000) == :ok
    end

    test "a tenant above its share stays held while it is still above it", %{pid: pid} do
      put_tenant_rows("tenant-a", 3)
      put_tenant_rows("tenant-b", 1)
      {producer, _row_id} = blocked_producer("tenant-a")

      drain(pid)
      refute Task.yield(producer, 150)

      :ets.delete_all_objects(@table)
      :ets.delete_all_objects(@tenant_rows)
      drain(pid)
      assert Task.await(producer, 1_000) == :ok
    end
  end

  # ── helpers ────────────────────────────────────────────────────────────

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

  defp record_as(tenant) do
    WebSocketMessageBuffer.record_message_async(%{id: make_ref()}, %{tenant_id: tenant})
  end

  defp blocked_producer(tenant) do
    row_id = make_ref()

    producer =
      Task.async(fn ->
        WebSocketMessageBuffer.record_message_async(%{id: row_id}, %{tenant_id: tenant})
      end)

    refute Task.yield(producer, 150), "the producer of #{tenant} was not held"
    {producer, row_id}
  end

  defp start_buffer do
    {:ok, pid} = WebSocketMessageBuffer.start_link(flush_interval: 60_000)
    Process.unlink(pid)
    # Let the first, immediate tick pass so that the next one is the test's.
    _ = :sys.get_state(pid)
    pid
  end

  defp stop(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      2_000 -> flunk("the buffer did not stop")
    end
  end

  # Rows the drain leaves in place: it skips anything that is not a buffered
  # message, so they hold the depth without reaching the database.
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

  defp blocked_producer do
    row_id = make_ref()

    producer =
      Task.async(fn -> WebSocketMessageBuffer.record_message_async(%{id: row_id}, %{}) end)

    refute Task.yield(producer, 150), "the producer was not held above high water"
    {producer, row_id}
  end

  # A drain pass. The rows producers recorded in the test are removed first,
  # as rows that have landed: their records are not ones the database takes.
  defp drain(pid) do
    :ets.match_delete(@table, {:_, {:_, :_, :_}})
    send(pid, :flush_tick)
    _ = :sys.get_state(pid)
    :ok
  end
end
