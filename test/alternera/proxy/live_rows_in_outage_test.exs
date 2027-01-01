defmodule Alternera.Proxy.LiveRowsInOutageTest do
  @moduledoc """
  While the database is away the monitor gets a row as it is buffered, and not
  a second time once it is stored: an exchange, a WebSocket session and a
  WebSocket message.
  """
  # async: false — the outage flag, the named flushers and the StreamBuffer are
  # global.
  use Alternera.DataCase, async: false

  @moduletag :use_traffic_repo

  import Alternera.TestHelpers, only: [create_tenant: 1, assert_eventually: 2]
  import Ecto.Query

  alias Alternera.Proxy.ExchangeBuffer
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.WebSocketMessageBuffer
  alias Alternera.Proxy.WebSocketRecorder
  alias Alternera.Proxy.WebSocketSessionBuffer
  alias Alternera.StreamBuffer
  alias Alternera.StreamTypes
  alias Alternera.TrafficRepo

  setup do
    for buffer <- [WebSocketMessageBuffer, WebSocketSessionBuffer], do: buffer.flush()
    :ets.delete_all_objects(:exchange_buffer)
    # Nothing is written until the test says so.
    Alternera.RecordingBuffers.suspend()
    RecordingOutage.database_up()

    tenant = create_tenant(%{})
    name = StreamTypes.normalize_tenant_id(tenant.id)

    streams = [
      StreamTypes.http_exchanges(name),
      StreamTypes.websocket_sessions(name),
      StreamTypes.websocket_messages(name)
    ]

    StreamBuffer.subscribe(streams, self(), [])

    on_exit(fn ->
      RecordingOutage.database_up()
      :ets.delete_all_objects(:exchange_buffer)
      :ets.delete_all_objects(:exchange_buffer_tenant_rows)
    end)

    %{tenant: tenant}
  end

  test "a row is told at once in an outage, and once", %{tenant: tenant} do
    RecordingOutage.database_down(%RuntimeError{message: "away"})
    ids = record_each(tenant)
    assert Enum.sort(told(3)) == Enum.sort(ids)

    store(ids)
    assert told(1, 1_500) == []
  end

  test "a row is told once it is stored when the database is there", %{tenant: tenant} do
    ids = record_each(tenant)
    assert told(1, 1_500) == []

    store(ids)
    assert Enum.sort(told(3)) == Enum.sort(ids)
  end

  defp record_each(tenant) do
    session = record_session(tenant)
    [record_exchange(tenant), session, record_message(tenant, session)]
  end

  # The ids of the rows the monitor is told of: waits for `count` of them.
  defp told(count, timeout \\ 5_000, ids \\ [])
  defp told(count, _timeout, ids) when length(ids) >= count, do: ids

  defp told(count, timeout, ids) do
    receive do
      {:stream_batch, _stream, %{messages: messages}} ->
        told(count, timeout, ids ++ for({_event, %{id: id}} <- messages, do: id))
    after
      timeout -> ids
    end
  end

  defp store([exchange, session, message]) do
    RecordingOutage.database_up()
    start_supervised!({ExchangeBuffer, flush_interval: 10})
    for buffer <- [WebSocketSessionBuffer, WebSocketMessageBuffer], do: :sys.resume(buffer)

    for {table, id} <- [
          {"http_exchanges", exchange},
          {"websocket_sessions", session},
          {"websocket_messages", message}
        ] do
      query = from(r in table, where: r.id == ^Ecto.UUID.dump!(id), select: count())
      assert_eventually(fn -> assert TrafficRepo.one(query) == 1 end, timeout: 5_000)
    end
  end

  defp record_exchange(tenant) do
    id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    row = %{
      id: Ecto.UUID.dump!(id),
      tenant_id: Ecto.UUID.dump!(tenant.id),
      method: "GET",
      url: "https://api.example.com/x",
      status_code: 200,
      response_time_us: 900,
      request_headers: %{},
      response_headers: %{},
      query_params: %{},
      requested_at: now,
      responded_at: now,
      created_at: now,
      direction: "forward"
    }

    exchange = %{id: id, tenant_id: tenant.id, requested_at: now, responded_at: now}
    :ok = ExchangeBuffer.record_exchange_async(row, exchange)
    id
  end

  defp record_session(tenant) do
    {:ok, %{id: id}} =
      WebSocketRecorder.record_session_buffered(%{
        session_id: "live-in-outage-#{System.unique_integer([:positive])}",
        tenant_id: tenant.id,
        client_ip: "127.0.0.1",
        client_port: 12_345,
        upstream_url: "ws://upstream.test/sock",
        upstream_host: "upstream.test",
        upstream_port: 80,
        protocol: "ws"
      })

    id
  end

  defp record_message(tenant, session_id) do
    id = Uniq.UUID.uuid7()
    now = DateTime.utc_now()

    attrs = %{
      direction: "client_to_server",
      message_type: "text",
      opcode: 1,
      payload_size: 5,
      payload_preview: "hello",
      sequence_number: 1,
      timestamp: now
    }

    row =
      Map.merge(attrs, %{
        id: Ecto.UUID.dump!(id),
        session_id: Ecto.UUID.dump!(session_id),
        tenant_id: Ecto.UUID.dump!(tenant.id),
        payload_text: "hello",
        payload_storage_type: "inline_text",
        inserted_at: now,
        updated_at: now
      })

    attrs = Map.merge(attrs, %{id: id, session_id: session_id, tenant_id: tenant.id})
    :ok = WebSocketMessageBuffer.record_message_async(row, attrs)
    id
  end
end
