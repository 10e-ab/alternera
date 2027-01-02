defmodule Alternera.Proxy.ConnectionBufferTest do
  @moduledoc """
  Connection rows through `ConnectionBuffer`, from `ConnectionRecorder` to the
  database: a connection closed before its row is written is one insert, a
  later change is an update, and no close is lost to a flush that is going.
  """
  # async: false — a named flusher, shared tables, the marks in the application
  # environment, the outage flag and the shared sandbox the flush tasks write
  # through, all global.
  use Alternera.DataCase, async: false

  @moduletag :use_traffic_repo

  import Ecto.Query

  alias Alternera.Proxy.Connect
  alias Alternera.Proxy.ConnectionBuffer
  alias Alternera.Proxy.ConnectionRecorder
  alias Alternera.Proxy.ExchangeBuffer
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RecordingWatermark
  alias Alternera.SettingsCache
  alias Alternera.StreamBuffer
  alias Alternera.StreamTypes
  alias Alternera.TrafficRepo

  @tables [:connection_buffer, :connection_buffer_changes, :connection_buffer_tenant_rows]

  setup do
    previous = Application.get_env(:alternera, :connection_buffer, [])
    clear()
    Alternera.RecordingBuffers.suspend([ConnectionBuffer])
    RecordingOutage.database_up()

    on_exit(fn ->
      Application.put_env(:alternera, :connection_buffer, previous)
      RecordingOutage.database_up()
      clear()
    end)

    %{tenant: Alternera.TestHelpers.create_tenant(), previous: previous}
  end

  defp clear do
    Enum.each(@tables, &:ets.delete_all_objects/1)
    :ets.delete_all_objects(:recording_outage_shed)
  end

  # Only the test's own flushes drain it, once the first pass has run.
  defp start_buffer do
    pid = start_supervised!({ConnectionBuffer, flush_interval_ms: 60_000})
    {:ok, _} = ConnectionBuffer.flush()
    pid
  end

  defp open_inbound(tenant, attrs \\ %{}) do
    ConnectionRecorder.record_inbound_open(
      Map.merge(
        %{
          connection_id: "1",
          connection_type: :http,
          client_ip: "127.0.0.1",
          client_port: 5_000,
          tenant_id: tenant.id
        },
        attrs
      )
    )
  end

  defp open_outbound(tenant) do
    ConnectionRecorder.record_outbound_open(%{
      pool_type: :h1,
      host: "upstream.test",
      port: 80,
      connection_type: :http,
      tenant_id: tenant.id
    })
  end

  defp inbound(id) do
    TrafficRepo.one(
      from c in "inbound_connections",
        where: c.id == type(^id, :binary_id),
        select:
          map(c, [
            :disconnected_at,
            :close_reason,
            :bytes_sent,
            :auth_method,
            :total_request_count,
            :streams_refused_count,
            :streams_refused_reasons,
            :client_max_concurrent_streams,
            :target_host
          ])
    )
  end

  # Whether the row of `id`, or a change to it, is still buffered. Not
  # `buffered_count/0`: a connection an earlier test left open can close now,
  # and its change waits in the same tables.
  defp waits?(id) do
    id = Ecto.UUID.dump!(id)
    Enum.any?([:connection_buffer, :connection_buffer_changes], &:ets.member(&1, id))
  end

  # Runs `fun` in the flushing task after the first statement that `match`es.
  defp on_statement(match, fun) do
    first = :atomics.new(1, [])
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:alternera, :traffic_repo, :query],
      fn _event, _measurements, %{query: query}, _config ->
        if query =~ match and :atomics.add_get(first, 1, 1) == 1, do: fun.()
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp statements do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:alternera, :traffic_repo, :query],
      fn _event, _measurements, %{query: query}, _config ->
        if query =~ "_connections", do: send(test, {:statement, query})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  test "a connection closed before the flush is one insert and no update", %{tenant: tenant} do
    start_buffer()
    statements()

    id = open_inbound(tenant)
    ConnectionRecorder.update_inbound_auth(id, "basic", nil)
    ConnectionRecorder.update_inbound_client_settings(id, 100, nil)
    ConnectionRecorder.record_inbound_close(id, :normal, %{request_count: 1, bytes_sent: 9})
    assert inbound(id) == nil
    assert_received {:statement, "SELECT" <> _}

    assert {:ok, 1} = ConnectionBuffer.flush()

    assert %{
             close_reason: "normal",
             bytes_sent: 9,
             total_request_count: 1,
             auth_method: "basic",
             client_max_concurrent_streams: 100,
             disconnected_at: %{}
           } = inbound(id)

    assert_received {:statement, "INSERT" <> _}
    refute_received {:statement, "UPDATE" <> _}
    refute waits?(id)
  end

  test "changes to written rows are one update per table", %{tenant: tenant} do
    start_buffer()
    ids = for _ <- 1..3, do: open_inbound(tenant)
    out = open_outbound(tenant)
    {:ok, 4} = ConnectionBuffer.flush()
    assert %{disconnected_at: nil, bytes_sent: 0} = inbound(hd(ids))

    statements()
    [first, second, third] = ids

    ConnectionRecorder.record_inbound_close(first, :normal, %{tenant_id: tenant.id, bytes_sent: 1})

    # No tenant named: it is read from the row.
    ConnectionRecorder.record_inbound_close(second, :idle_timeout, %{target_host: "a.test"})
    ConnectionRecorder.update_inbound_auth(third, "ip", nil)
    ConnectionRecorder.record_outbound_close(out, :normal, %{tenant_id: tenant.id})
    assert {:ok, 4} = ConnectionBuffer.flush()

    assert %{close_reason: "normal", bytes_sent: 1, target_host: nil} = inbound(first)
    assert %{close_reason: "idle_timeout", target_host: "a.test"} = inbound(second)
    assert %{disconnected_at: nil, auth_method: "ip"} = inbound(third)

    assert TrafficRepo.exists?(
             from c in "outbound_connections",
               where: c.id == type(^out, :binary_id) and not is_nil(c.disconnected_at)
           )

    refute Enum.any?([out | ids], &waits?/1)
  end

  test "a close that comes while its row is being written is not lost", %{tenant: tenant} do
    start_buffer()
    id = open_inbound(tenant)

    on_statement("INSERT INTO \"inbound_connections\"", fn ->
      ConnectionRecorder.record_inbound_close(id, :normal, %{tenant_id: tenant.id})
    end)

    assert {:ok, 2} = ConnectionBuffer.flush()
    assert %{close_reason: "normal"} = inbound(id)
    refute waits?(id)
  end

  test "a close is not lost to a row whose first insert landed unanswered", %{tenant: tenant} do
    start_buffer()
    stream = StreamTypes.inbound_connections(tenant.id)
    StreamBuffer.subscribe([stream], self(), active_tab: "connections", paused: false)
    id = open_inbound(tenant)
    waiting = :ets.tab2list(:connection_buffer)
    {:ok, 1} = ConnectionBuffer.flush()

    # The row still waits, as after an insert whose answer never came.
    :ets.insert(:connection_buffer, waiting)
    ConnectionRecorder.record_inbound_close(id, :normal, %{tenant_id: tenant.id})
    ConnectionBuffer.flush()

    assert %{close_reason: "normal"} = inbound(id)
    refute waits?(id)

    # The insert leaves the close to the update, and only that one tells it.
    assert_closed_event(stream, id)
    ConnectionBuffer.flush()
    refute_receive {:stream_batch, ^stream, _batch}, 1_200
  end

  test "only a close changes a closed row, and refusals never go down", %{tenant: tenant} do
    start_buffer()

    # Waiting, and then written: the same rules on both sides of the flush.
    for flush_between? <- [false, true] do
      id = open_inbound(tenant)
      if flush_between?, do: ConnectionBuffer.flush()

      ConnectionRecorder.update_inbound_stream_refusals(id, 5, %{"rate" => 5})
      ConnectionRecorder.update_inbound_stream_refusals(id, 3, %{"rate" => 3})
      ConnectionBuffer.flush()
      assert %{streams_refused_count: 5, streams_refused_reasons: %{"rate" => 5}} = inbound(id)

      if flush_between?, do: ConnectionBuffer.flush()
      ConnectionRecorder.record_inbound_close(id, :normal, %{tenant_id: tenant.id})
      if flush_between?, do: ConnectionBuffer.flush()
      ConnectionRecorder.update_inbound_auth(id, "late", nil)
      ConnectionRecorder.update_inbound_stream_refusals(id, 9, %{"rate" => 9})
      ConnectionBuffer.flush()

      assert %{streams_refused_count: 5, auth_method: nil, close_reason: "normal"} = inbound(id)
      refute waits?(id)
    end
  end

  test "a row refused for its close is kept as it opened", %{tenant: tenant} do
    start_buffer()
    stream = StreamTypes.inbound_connections(tenant.id)
    StreamBuffer.subscribe([stream], self(), active_tab: "connections", paused: false)
    good = open_inbound(tenant)
    id = open_inbound(tenant)
    # Over a bigint: the database refuses it, in the row and in the update.
    ConnectionRecorder.record_inbound_close(id, :normal, %{
      tenant_id: tenant.id,
      request_count: Integer.pow(2, 70)
    })

    ConnectionBuffer.flush()
    assert %{disconnected_at: nil} = inbound(good)
    assert %{disconnected_at: nil} = inbound(id)
    refute waits?(good) or waits?(id)
    # Who watches is told all the same: the connection is closed.
    assert_closed_event(stream, id)
  end

  test "a close is told though its row was refused for good", %{tenant: tenant} do
    start_buffer()
    stream = StreamTypes.inbound_connections(tenant.id)
    StreamBuffer.subscribe([stream], self(), active_tab: "connections", paused: false)
    id = open_inbound(tenant, %{client_port: Integer.pow(2, 70)})
    ConnectionRecorder.record_inbound_close(id, :normal, %{tenant_id: tenant.id})

    ConnectionBuffer.flush()
    assert inbound(id) == nil
    refute waits?(id)
    assert_closed_event(stream, id)
  end

  test "a connection that was shed is not recorded again", %{tenant: tenant} do
    test = self()

    record = fn ->
      send(test, :recorded)
      open_inbound(tenant)
    end

    assert ConnectionRecorder.recorded_inbound(%{inbound_connection_id: nil}, record) == nil
    assert ConnectionRecorder.recorded_inbound(%{inbound_connection_id: "id"}, record) == "id"
    refute_received :recorded
    assert is_binary(ConnectionRecorder.recorded_inbound(%{}, record))
  end

  test "a change to a row that was never written is dropped", %{tenant: tenant} do
    start_buffer()
    [known, unknown] = ids = [Ecto.UUID.generate(), Ecto.UUID.generate()]
    ConnectionRecorder.record_inbound_close(known, :normal, %{tenant_id: tenant.id})
    ConnectionRecorder.record_inbound_close(unknown)
    assert {:ok, 2} = ConnectionBuffer.flush()
    refute Enum.any?(ids, &waits?/1)
  end

  test "a large batch, closed and open, is written whole", %{tenant: tenant} do
    start_buffer()
    ids = for _ <- 1..1_200, do: open_inbound(tenant)
    {closed, open} = Enum.split(ids, 900)
    Enum.each(closed, &ConnectionRecorder.record_inbound_close(&1, :normal, %{bytes_sent: 7}))
    assert {:ok, 1_200} = ConnectionBuffer.flush()

    Enum.each(open, &ConnectionRecorder.record_inbound_close(&1, :normal, %{bytes_sent: 7}))
    assert {:ok, 300} = ConnectionBuffer.flush()

    tenant_id = Ecto.UUID.dump!(tenant.id)

    assert TrafficRepo.aggregate(
             from(c in "inbound_connections",
               where: c.tenant_id == ^tenant_id and c.bytes_sent == 7
             ),
             :count
           ) == 1_200
  end

  test "rows that wait survive the flusher, and a stop writes them", %{tenant: tenant} do
    pid = start_buffer()
    first = open_inbound(tenant)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    # Its close goes to the buffer, flusher or not.
    ConnectionRecorder.record_inbound_close(first, :normal, %{tenant_id: tenant.id})
    Alternera.TestHelpers.assert_eventually(fn -> assert ConnectionBuffer.available?() end)
    second = open_inbound(tenant)
    :ok = stop_supervised(ConnectionBuffer)

    assert %{close_reason: "normal"} = inbound(first)
    assert %{disconnected_at: nil} = inbound(second)
  end

  describe "a full buffer" do
    setup %{tenant: tenant, previous: previous} do
      Application.put_env(
        :alternera,
        :connection_buffer,
        Keyword.merge(previous, high_water_rows: 3, low_water_rows: 1)
      )

      start_buffer()
      for _ <- 1..4, do: open_outbound(tenant)
      :ok
    end

    test "holds a new client connection until there is room, not one to an upstream",
         %{tenant: tenant} do
      assert is_binary(open_outbound(tenant))
      opening = Task.async(fn -> open_inbound(tenant) end)
      refute Task.yield(opening, 150), "the connection was not held"

      ConnectionBuffer.flush()
      assert is_binary(Task.await(opening, 5_000))
    end

    test "lets it pass unrecorded in an outage when its tenant chose to", %{tenant: tenant} do
      pass_traffic(tenant)
      RecordingOutage.database_down(%RuntimeError{message: "away"})

      assert open_inbound(tenant) == nil
      assert RecordingOutage.shed_counts() == %{{tenant.id, :connections} => 1}
    end

    test "refuses a refusing tenant at the door, tunnels too", %{tenant: tenant} do
      refute ExchangeBuffer.refusing?(tenant.id)
      set_policy(tenant, :refuse)
      assert Connect.refuse_in_outage(tenant.id) == :ok

      # The exchange buffer is empty: this buffer's mark is what refuses.
      RecordingOutage.database_down(%RuntimeError{message: "away"})
      assert ExchangeBuffer.refusing?(tenant.id)
      assert {:refuse, "HTTP/1.1 503 " <> _} = Connect.refuse_in_outage(tenant.id)
      assert RecordingOutage.shed_counts() == %{{tenant.id, :refused} => 1}

      :ets.delete_all_objects(:connection_buffer)
      refute ExchangeBuffer.refusing?(tenant.id)
    end

    test "lets those go that were held before the outage was noticed", %{tenant: tenant} do
      other = Alternera.TestHelpers.create_tenant()
      pass_traffic(tenant)
      # A write an earlier test left behind may have failed since `setup`.
      RecordingOutage.database_up()

      passing = Task.async(fn -> open_inbound(tenant) end)
      holding = Task.async(fn -> open_inbound(other) end)

      Alternera.TestHelpers.assert_eventually(fn ->
        refute RecordingOutage.down?(), "a write of another test failed meanwhile"
        assert %{held_producers: 2} = ConnectionBuffer.stats()
      end)

      # What the flusher does when a chunk answers, here one that found the
      # database away.
      spec = ConnectionBuffer.watermark()

      :sys.replace_state(ConnectionBuffer, fn state ->
        RecordingOutage.database_down(%RuntimeError{message: "away"})
        %{state | waiters: RecordingWatermark.release(spec, state.waiters)}
      end)

      assert Task.await(passing, 5_000) == nil
      assert RecordingOutage.shed_counts() == %{{tenant.id, :connections} => 1}
      refute Task.yield(holding, 100), "a tenant that holds was let go"

      RecordingOutage.database_up()
      ConnectionBuffer.flush()
      assert is_binary(Task.await(holding, 5_000))
    end
  end

  defp assert_closed_event(stream, id) do
    assert_receive {:stream_batch, ^stream, %{messages: messages}}, 5_000

    case Enum.filter(messages, &match?({:inbound_close, %{id: ^id}}, &1)) do
      [] -> assert_closed_event(stream, id)
      closes -> assert [{:inbound_close, %{close_reason: "normal"}}] = closes
    end
  end

  defp pass_traffic(tenant), do: set_policy(tenant, :pass)

  defp set_policy(tenant, policy) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(:update_recording, %{database_outage_policy: policy},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    :ok = SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
  end
end
