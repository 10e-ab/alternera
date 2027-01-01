defmodule Alternera.Proxy.RecordingSpool.OutageTest do
  @moduledoc """
  From a full recording buffer to the disk and from there to the database:
  the buffers' side (`RecordingFlusher`) with the spool, and the replay.
  """
  # async: false — named flushers and the node's spool replaced by the test's,
  # shared tables, the marks in the application environment, the outage flag
  # and the shared sandbox the flush tasks write through, all global.
  use Alternera.DataCase, async: false

  @moduletag :use_traffic_repo

  import Alternera.SpoolHelpers
  import Alternera.TestHelpers, only: [create_tenant: 0, assert_eventually: 2]
  import Ecto.Query

  alias Alternera.InstanceIdentity
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.ConnectionBuffer
  alias Alternera.Proxy.ConnectionRecorder
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.ExchangeBuffer
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RecordingSpool
  alias Alternera.Proxy.RecordingSpool.Replayer
  alias Alternera.Proxy.RecordingSpool.Store
  alias Alternera.Proxy.WebSocketMessageBuffer
  alias Alternera.SettingsCache
  alias Alternera.Testing.TestExecutionBuffer
  alias Alternera.TrafficRepo

  @tables [
    :exchange_buffer,
    :exchange_buffer_tenant_rows,
    :connection_buffer,
    :connection_buffer_changes,
    :connection_buffer_tenant_rows,
    :connection_buffer_on_disk,
    :recording_outage_shed
  ]

  setup do
    previous =
      for key <- [:exchange_buffer, :connection_buffer],
          do: {key, Application.get_env(:alternera, key, [])}

    Alternera.RecordingBuffers.suspend([ExchangeBuffer, ConnectionBuffer])
    clear()

    for {key, config} <- previous do
      Application.put_env(
        :alternera,
        key,
        Keyword.merge(config, high_water_rows: 10, low_water_rows: 5)
      )
    end

    on_exit(fn ->
      for {key, config} <- previous, do: Application.put_env(:alternera, key, config)
      clear()
    end)

    replace_spool()
    %{tenant: set(create_tenant(), :spool), other: set(create_tenant(), :hold)}
  end

  defp clear do
    Enum.each(@tables, &:ets.delete_all_objects/1)
    RecordingOutage.database_up()
  end

  defp set(tenant, policy, full \\ :hold) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(
        :update_recording,
        %{database_outage_policy: policy, spool_full_policy: full},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    :ok = SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  defp away do
    RecordingOutage.database_down(%RuntimeError{message: "away"})
    :ok
  end

  # The health check says that the database is away: nothing is written there.
  defp hold_writes do
    words = :persistent_term.get({DatabaseHealth, :shared})
    away()
    :atomics.put(words, 1, 1)
    on_exit(fn -> :atomics.put(words, 1, 0) end)

    fn ->
      :atomics.put(words, 1, 0)
      RecordingOutage.database_up()
    end
  end

  defp exchange(tenant, opts \\ []) do
    id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    row = %{
      id: Ecto.UUID.dump!(id),
      tenant_id: Ecto.UUID.dump!(tenant.id),
      method: "GET",
      url: "http://upstream.test/",
      status_code: 200,
      requested_at: now,
      created_at: now
    }

    exchange = %{id: id, tenant_id: tenant.id, requested_at: now, responded_at: now}
    :ok = ExchangeBuffer.record_exchange_async(row, exchange, opts)
    id
  end

  defp stored(ids) do
    TrafficRepo.aggregate(
      from(e in "http_exchanges", where: e.id in ^Enum.map(ids, &Ecto.UUID.dump!/1)),
      :count
    )
  end

  defp start_replayer(ready \\ fn previous -> {nil, previous} end),
    do: start_supervised!({Replayer, name: :test_replayer, ready: ready, first_step_ms: 0})

  defp replayed(check),
    do: assert_eventually(fn -> assert RecordingSpool.empty?() and check.() end, timeout: 5_000)

  test "a full table goes to disk for a tenant that spools, and comes back", context do
    back = hold_writes()
    mine = for _ <- 1..20, do: exchange(context.tenant)
    others = for _ <- 1..3, do: exchange(context.other)
    start_supervised!({ExchangeBuffer, flush_interval: 10, flush_batch_size: 4})

    assert_eventually(fn -> assert :ets.info(:exchange_buffer, :size) < 10 end, timeout: 5_000)
    # Of the tenant that holds, every row is still here, and nobody waits.
    assert Enum.all?(others, &:ets.member(:exchange_buffer, Ecto.UUID.dump!(&1)))
    assert ExchangeBuffer.hold_producer(context.tenant.id) == :ok
    assert stored(mine ++ others) == 0
    assert %{tenants: tenants} = RecordingSpool.status()
    assert Map.keys(tenants) == [context.tenant.id]

    back.()
    start_replayer()
    replayed(fn -> stored(mine ++ others) == 23 end)
  end

  test "a full spool leaves it to the tenant's choice for a full disk", context do
    stop_supervised!(RecordingSpool)
    start_spool(name: RecordingSpool, max_bytes: fn -> 1 end)
    hold_writes()
    :ok = RecordingSpool.append(context.tenant.id, 1, [:x], force: true)

    assert RecordingSpool.outage_policy(context.tenant.id) == :hold
    set(context.tenant, :spool, :pass)
    assert RecordingSpool.outage_policy(context.tenant.id) == :pass
    set(context.tenant, :spool, :refuse)
    for _ <- 1..11, do: exchange(context.tenant)
    assert ExchangeBuffer.refusing?(context.tenant.id)
    assert ExchangeBuffer.hold_producer(context.tenant.id) == :shed
  end

  test "what is left when the node stops goes to disk, whoever's it is", context do
    hold_writes()
    ids = for tenant <- [context.tenant, context.other], _ <- 1..3, do: exchange(tenant)
    start_supervised!({ExchangeBuffer, flush_interval: 60_000})
    :ok = stop_supervised(ExchangeBuffer)

    assert :ets.info(:exchange_buffer, :size) == 0
    assert RecordingSpool.status().rows == 6
    assert stored(ids) == 0
  end

  test "a stop does not wait for an insert that hangs when the database is away", context do
    back = hold_writes()
    ids = for _ <- 1..3, do: exchange(context.tenant)
    pid = start_supervised!({ExchangeBuffer, flush_interval: 60_000})
    back.()

    # A chunk whose task never answers: an insert in the pool's queue.
    :sys.replace_state(pid, fn state ->
      running = %{make_ref() => Enum.map(ids, &Ecto.UUID.dump!/1)}
      %{state | pass: %{chunks: [], running: running, drained: 0, refill?: false}}
    end)

    hold_writes()
    {us, :ok} = :timer.tc(fn -> stop_supervised(ExchangeBuffer) end)
    assert us < 5_000_000
    assert RecordingSpool.status().rows == 3
  end

  test "a buffer that does not spool keeps its rows, with a watermark or without", context do
    hold_writes()

    for {buffer, table} <- [
          {TestExecutionBuffer, :test_execution_buffer},
          {WebSocketMessageBuffer, :websocket_message_buffer}
        ] do
      # Suspended in the setup.
      pid = Process.whereis(buffer)
      :sys.resume(pid)
      id = Ecto.UUID.dump!(Uniq.UUID.uuid7())
      :ets.insert(table, {id, {%{id: id}, %{tenant_id: context.tenant.id}, nil, nil}})
      on_exit(fn -> :ets.delete(table, id) end)

      send(pid, :flush_tick)
      assert {:ok, 0} = buffer.flush()
      assert Process.whereis(buffer) == pid
      assert :ets.member(table, id)
      :ets.delete(table, id)
      :sys.suspend(pid)
    end

    assert RecordingSpool.status().rows == 0
  end

  test "a flush leaves the rows that are on their way to disk", context do
    pid = start_supervised!({ExchangeBuffer, flush_interval: 60_000})
    # Its first tick is over, and the next one is a minute away.
    {:ok, 0} = ExchangeBuffer.flush()
    going = for _ <- 1..2, do: exchange(context.tenant)
    picked = for _ <- 1..3, do: exchange(context.tenant)
    [going_ids, picked_ids] = for ids <- [going, picked], do: Enum.map(ids, &Ecto.UUID.dump!/1)

    :sys.replace_state(pid, fn state ->
      spool = %{
        state.spool
        | chunks: [{context.tenant.id, picked_ids}],
          running: %{make_ref() => going_ids}
      }

      %{state | spool: spool}
    end)

    assert {:ok, 3} = ExchangeBuffer.flush()
    assert stored(picked) == 3
    assert stored(going) == 0
    assert Enum.all?(going_ids, &:ets.member(:exchange_buffer, &1))
    :sys.replace_state(pid, &put_in(&1.spool.running, %{}))
  end

  test "a connection opened, spooled and then closed is closed in the database", context do
    back = hold_writes()
    start_supervised!({ConnectionBuffer, flush_interval_ms: 10})

    ids =
      for _ <- 1..12 do
        ConnectionRecorder.record_inbound_open(%{
          connection_id: "1",
          connection_type: :http,
          client_ip: "127.0.0.1",
          client_port: 5_000,
          tenant_id: context.tenant.id
        })
      end

    assert_eventually(fn -> assert :ets.info(:connection_buffer, :size) < 10 end, timeout: 5_000)
    on_disk = :ets.info(:connection_buffer_on_disk, :size)
    assert on_disk > 0

    for id <- ids,
        do: ConnectionRecorder.record_inbound_close(id, :client_closed, %{request_count: 3})

    back.()
    # The rows that are here are written, and the changes of those on disk follow
    # them there: none finds no row.
    assert_eventually(
      fn -> assert ConnectionBuffer.buffered_count() == 0 end,
      timeout: 5_000
    )

    start_replayer()
    replayed(fn -> :ets.info(:connection_buffer_on_disk, :size) == 0 end)

    closed =
      TrafficRepo.all(
        from c in "inbound_connections",
          where: c.id in ^Enum.map(ids, &Ecto.UUID.dump!/1) and not is_nil(c.disconnected_at),
          select: c.total_request_count
      )

    assert closed == List.duplicate(3, 12)
  end

  test "stored twice is stored once", context do
    row = %{
      id: Uniq.UUID.uuid7(:raw),
      tenant_id: Ecto.UUID.dump!(context.tenant.id),
      method: "GET",
      url: "http://upstream.test/",
      requested_at: DateTime.utc_now(),
      created_at: DateTime.utc_now()
    }

    frame = %{tenant: row.tenant_id, rows: 1, entries: [{:rows, "http_exchanges", [row]}]}
    assert {:ok, %{stored: 1, expired: 0, refused: 0}, tenants} = Store.frame(frame, %{})
    assert {:ok, %{stored: 1}, _tenants} = Store.frame(frame, tenants)
    assert stored([Ecto.UUID.load!(row.id)]) == 1
  end

  test "rows past their retention, of a deleted tenant, and ones that are refused", context do
    old = UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -3_000, :day))

    row = fn id, more ->
      Map.merge(
        %{
          id: Ecto.UUID.dump!(id),
          tenant_id: Ecto.UUID.dump!(context.tenant.id),
          method: "GET",
          url: "http://upstream.test/",
          requested_at: DateTime.utc_now(),
          created_at: DateTime.utc_now()
        },
        more
      )
    end

    good = Uniq.UUID.uuid7()
    rows = [row.(old, %{}), row.(good, %{}), row.(Uniq.UUID.uuid7(), %{no_such_column: 1})]
    # Two statements' worth: the unknown column would refuse the whole batch.
    frame = %{
      tenant: Ecto.UUID.dump!(context.tenant.id),
      rows: 3,
      entries: Enum.map(rows, &{:rows, "http_exchanges", [&1]})
    }

    assert {:ok, %{stored: 1, expired: 1, refused: 1}, _} = Store.frame(frame, %{})
    assert stored([good]) == 1

    gone = %{frame | tenant: <<5::128>>}
    assert {:ok, %{stored: 0, expired: 3}, _} = Store.frame(gone, %{})
  end

  test "a damaged segment does not stop the ones after it", context do
    :ok = RecordingSpool.append(context.tenant.id, 1, [:unknown_entry])
    {:ok, ref} = RecordingSpool.oldest()
    File.write!(ref.path, "nonsense")
    back = hold_writes()
    ids = for _ <- 1..12, do: exchange(context.tenant)
    start_supervised!({ExchangeBuffer, flush_interval: 10})
    assert_eventually(fn -> assert :ets.info(:exchange_buffer, :size) < 10 end, timeout: 5_000)
    back.()
    start_replayer()
    replayed(fn -> stored(ids) == 12 end)
    assert File.exists?(Path.rootname(ref.path) <> ".unreadable")
  end

  test "the replay waits while it is told to, and says why", context do
    :ok = RecordingSpool.append(context.tenant.id, 1, [:unknown_entry])
    start_replayer(fn previous -> {:buffers, previous} end)

    assert_eventually(
      fn -> assert Replayer.status(:test_replayer).state == {:waiting, :buffers} end,
      timeout: 2_000
    )

    refute RecordingSpool.empty?()
  end

  test "chunks picked for the disk and not started are not lost at a stop", context do
    hold_writes()
    ids = for _ <- 1..3, do: exchange(context.tenant)
    pid = start_supervised!({ExchangeBuffer, flush_interval: 60_000})

    :sys.replace_state(pid, fn state ->
      put_in(state.spool.chunks, [{context.tenant.id, Enum.map(ids, &Ecto.UUID.dump!/1)}])
    end)

    :ok = stop_supervised(ExchangeBuffer)
    assert RecordingSpool.status().rows == 3
  end

  defp open_connection(tenant) do
    ConnectionRecorder.record_inbound_open(%{
      connection_id: "1",
      connection_type: :http,
      client_ip: "127.0.0.1",
      client_port: 5_000,
      tenant_id: tenant.id
    })
  end

  defp connection(id) do
    TrafficRepo.one!(
      from c in "inbound_connections",
        where: c.id == ^Ecto.UUID.dump!(id),
        select: %{closed: not is_nil(c.disconnected_at), requests: c.total_request_count}
    )
  end

  test "a close that goes to disk with a row the database already has is applied", context do
    flusher = start_supervised!({ConnectionBuffer, flush_interval_ms: 60_000})
    id = open_connection(context.tenant)
    raw = Ecto.UUID.dump!(id)
    waiting = :ets.lookup(:connection_buffer, raw)
    {:ok, 1} = ConnectionBuffer.flush()
    # The chunks are this test's, as they are one task's: no pass beside it.
    :ok = :sys.suspend(flusher)
    # The insert landed and its answer was lost: the row is still here.
    :ets.insert(:connection_buffer, waiting)
    ConnectionRecorder.record_inbound_close(id, :client_closed, %{request_count: 7})
    assert {:flushed, 1} = ConnectionBuffer.spool_chunk(context.tenant.id, [raw], [])
    assert [{^raw, _tenant, 2}] = :ets.lookup(:connection_buffer_on_disk, raw)
    refute connection(id).closed
    :ok = :sys.resume(flusher)

    start_replayer()
    replayed(fn -> :ets.info(:connection_buffer_on_disk, :size) == 0 end)
    assert connection(id) == %{closed: true, requests: 7}
  end

  test "a connection counts as on disk until its last change is stored", context do
    flusher = start_supervised!({ConnectionBuffer, flush_interval_ms: 60_000})
    id = open_connection(context.tenant)
    raw = Ecto.UUID.dump!(id)
    # The chunks are this test's, as they are one task's: no pass beside it.
    :ok = :sys.suspend(flusher)
    {:flushed, 1} = ConnectionBuffer.spool_chunk(context.tenant.id, [raw], [])
    ConnectionRecorder.record_inbound_close(id, :client_closed, %{request_count: 2})
    {:flushed, 1} = ConnectionBuffer.flush_chunk([raw])
    {_ref, [first, second]} = read_oldest(RecordingSpool)

    assert {:ok, _counts, tenants} = Store.frame(first, %{})
    assert [{^raw, _tenant, 1}] = :ets.lookup(:connection_buffer_on_disk, raw)
    assert {:ok, _counts, _tenants} = Store.frame(second, tenants)
    assert :ets.lookup(:connection_buffer_on_disk, raw) == []
    assert connection(id) == %{closed: true, requests: 2}
    :ok = :sys.resume(flusher)
  end

  defp row(tenant, more \\ %{}) do
    Map.merge(
      %{
        id: Uniq.UUID.uuid7(:raw),
        tenant_id: Ecto.UUID.dump!(tenant.id),
        method: "GET",
        url: "http://upstream.test/",
        requested_at: DateTime.utc_now(),
        created_at: DateTime.utc_now()
      },
      more
    )
  end

  test "a row that fails with an unknown error is left out on the last try", context do
    good = row(context.tenant)
    bad = Map.put(row(context.tenant), {:not, :a_column}, 1)
    entries = [{:rows, "http_exchanges", [good, bad]}]
    frame = %{tenant: good.tenant_id, rows: 2, entries: entries}

    assert {:error, error, tenants} = Store.frame(frame, %{})
    refute Store.outage?(error)
    # It says nothing about the database.
    assert Store.trial(frame, 2, tenants) == :ok
    assert {:ok, %{stored: 1, refused: 1}, _} = Store.frame(frame, tenants, true)
    assert stored([Ecto.UUID.load!(good.id)]) == 1
  end

  test "what is an outage" do
    closed = %DBConnection.ConnectionError{message: "closed"}
    assert Store.outage?(closed)
    assert Store.outage?({:noproc, :pool})
    wrapped = %Ash.Error.Unknown.UnknownError{error: closed}
    assert Store.outage?(%Ash.Error.Unknown{errors: [wrapped]})
    refute Store.outage?(%ArgumentError{message: "no"})
  end

  test "a segment whose file is gone does not stop the ones after it", context do
    :ok =
      RecordingSpool.append(context.tenant.id, 1, [
        {:rows, "http_exchanges", [row(context.tenant)]}
      ])

    {:ok, ref} = RecordingSpool.oldest()
    File.rm!(ref.path)
    kept = row(context.tenant)
    :ok = RecordingSpool.append(context.tenant.id, 1, [{:rows, "http_exchanges", [kept]}])
    start_replayer()
    replayed(fn -> stored([Ecto.UUID.load!(kept.id)]) == 1 end)
    assert %{rows: 0, bytes: 0} = RecordingSpool.status()
  end

  test "an exchange's executions have the same ids however often they are built", context do
    test_pid = self()
    handler = "written-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:alternera, :pipelines, :execution, :written],
      fn _event, _count, meta, _config -> send(test_pid, {:written, meta.pipeline_id}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    pipeline_id = Uniq.UUID.uuid7()
    data = %{pipeline_id: pipeline_id, summary: %{}, success: true}
    id = exchange(context.tenant, matching_pipelines: [%{id: pipeline_id, execution_data: data}])
    raw = Ecto.UUID.dump!(id)
    waiting = :ets.lookup(:exchange_buffer, raw)

    for _ <- 1..2 do
      :ets.insert(:exchange_buffer, waiting)
      assert {:flushed, 1} = ExchangeBuffer.spool_chunk(context.tenant.id, [raw], [])
      assert_receive {:written, ^pipeline_id}
    end

    {_ref, frames} = read_oldest(RecordingSpool)

    assert [[same], [same]] =
             for(
               %{entries: entries} <- frames,
               {:rows, "pipeline_executions", rows} <- entries,
               do: Enum.map(rows, & &1.id)
             )

    assert <<_ms::48, 7::4, _::12, 2::2, _::62>> = same
  end

  test "connections of another instance are left to the orphan sweep, and each time is told",
       context do
    connection = fn ->
      %{
        id: Uniq.UUID.uuid7(:raw),
        tenant_id: Ecto.UUID.dump!(context.tenant.id),
        instance_id: "gone-for-good",
        connection_id: "1",
        connection_type: "http",
        client_ip: "127.0.0.1",
        client_port: 1,
        connected_at: DateTime.utc_now(),
        inserted_at: DateTime.utc_now(),
        updated_at: DateTime.utc_now()
      }
    end

    spool = fn ->
      :ok =
        RecordingSpool.append(context.tenant.id, 1, [
          {:rows, "inbound_connections", [connection.()]}
        ])
    end

    reference = "recording_spool_stored:#{InstanceIdentity.id()}:#{context.tenant.id}"
    notice = fn -> SystemNotifications.fetch(reference, tenant_id: context.tenant.id) end

    spool.()
    start_replayer()
    replayed(fn -> notice.() != nil end)

    assert [~N[1970-01-01 00:00:00.000000]] =
             Alternera.Repo.all(
               from r in "instance_registry",
                 where: r.instance_id == "gone-for-good",
                 select: r.last_heartbeat_at
             )

    notice.()
    |> Ash.Changeset.for_update(:acknowledge, %{}, authorize?: false, tenant: context.tenant.id)
    |> Ash.update!(authorize?: false)

    assert notice.().acknowledged_at
    spool.()
    replayed(fn -> notice.().acknowledged_at == nil end)
  end
end
