defmodule AlterneraProxyWeb.ProxyMonitor.WsSessionsBroadcastPayloadTest do
  @moduledoc """
  A session recorded through `WebSocketSessionBuffer` reaches the monitor as a
  plain map rather than as the `%WebSocketSession{}` the non-buffered path
  broadcasts, and that map has to carry everything the sessions tab reads.

  It did not. `inbound_connection_id` was missing, so
  `session_connection_matches?/2` saw `""` for every buffered session and an
  Inbound Conn ID filter hid all of them — until a reload, where the list
  query found them again. The map was written out separately from the raw
  insert's row; both now come from
  `WebSocketRecorder.new_session_payload/1`.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxyWeb.ListHelpers

  import Ecto.Query, only: [from: 2]

  alias AlterneraProxy.Proxy.WebSocketRecorder

  @table "#websocket-sessions-stream"
  @tab "/monitor?monitor_tab=websocket"
  @connection_id "019ff1b3-d09b-791e-86d1-4f9145fd58b5"
  @other_connection_id "019ff1b3-d09b-791e-86d1-4f9145fd58b6"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "WS Broadcast Shape User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp session_attrs(tenant, overrides) do
    Map.merge(
      %{
        id: Uniq.UUID.uuid7(),
        session_id: "session-#{System.unique_integer([:positive])}",
        tenant_id: tenant.id,
        client_ip: "127.0.0.1",
        client_port: 12_345,
        upstream_url: "wss://app.example.test/socket",
        upstream_host: "app.example.test",
        upstream_port: 443,
        protocol: "wss",
        connected_at: DateTime.utc_now(),
        inbound_connection_id: @connection_id
      },
      overrides
    )
  end

  describe "the payload the buffer broadcasts" do
    # Mirrors `websocket_session_display_fields/0` in WebSocketTab, which is
    # what the tab selects for a listed row. A live row that is missing one of
    # these renders blank where a listed row does not, and — for the fields
    # the filters read — is judged on a value it never had.
    @display_fields ~w(id session_id client_ip client_port upstream_url query_params
                       upstream_host upstream_port protocol status connected_at
                       disconnected_at instance_id bytes_sent bytes_received
                       messages_sent messages_received close_code close_reason
                       headers metadata inbound_connection_id)a

    test "carries every field the sessions tab reads off a row", %{tenant: tenant} do
      payload = WebSocketRecorder.new_session_payload(session_attrs(tenant, %{}))

      missing = Enum.reject(@display_fields, &Map.has_key?(payload, &1))

      assert missing == [],
             "the broadcast payload is missing #{inspect(missing)}, which the tab reads"
    end

    test "carries the inbound connection id", %{tenant: tenant} do
      payload = WebSocketRecorder.new_session_payload(session_attrs(tenant, %{}))

      assert payload.inbound_connection_id == @connection_id
    end

    test "a new session is reported as connecting and still open", %{tenant: tenant} do
      payload = WebSocketRecorder.new_session_payload(session_attrs(tenant, %{}))

      assert payload.status == "connecting"
      assert payload.disconnected_at == nil
      assert payload.close_code == nil
    end

    # Every connect and close update the recorder broadcasts is this map with
    # the change merged in. It used to hold five keys, and the first live
    # update crashed the monitor's Sessions tab on `session.upstream_host`.
    test "the session the recorder tracks, which updates are merged into, carries them too",
         %{tenant: tenant} do
      attrs = session_attrs(tenant, %{})

      {:noreply, state} =
        WebSocketRecorder.handle_cast({:register_session, attrs}, %{sessions: %{}})

      tracked = state.sessions[attrs.session_id]
      missing = Enum.reject(@display_fields, &Map.has_key?(tracked, &1))

      assert missing == [],
             "the tracked session is missing #{inspect(missing)}, which the tab reads"

      assert tracked.messages_recording_skipped == 0
      assert tracked.recording_stopped_reason == nil
    end
  end

  describe "the close update the recorder broadcasts" do
    # The raw close UPDATE runs on TrafficRepo, in this process.
    @describetag :use_traffic_repo

    # The tracked session starts with zeroed counters. The close wrote the
    # real totals to the row but broadcast only the close fields, so the live
    # row showed a closed session with 0 messages and 0 bytes.
    test "carries the session's final counters", %{tenant: tenant} do
      attrs = session_attrs(tenant, %{})

      {1, _} =
        AlterneraProxy.TrafficRepo.insert_all("websocket_sessions", [
          WebSocketRecorder.build_db_record(attrs, attrs.connected_at)
        ])

      {:noreply, state} =
        WebSocketRecorder.handle_cast({:register_session, attrs}, %{sessions: %{}})

      :ets.insert(
        :websocket_recorder_counters,
        {attrs.session_id, 0, 12_000, 3_400, 25, 15, tenant.id, attrs.id}
      )

      stream = AlterneraProxy.StreamTypes.websocket_sessions(tenant.id)
      :ok = AlterneraProxy.StreamBuffer.subscribe([stream], self())
      on_exit(fn -> AlterneraProxy.StreamBuffer.unsubscribe(self()) end)

      {:noreply, _state} =
        WebSocketRecorder.handle_cast({:record_close, attrs.session_id, 1000, "normal"}, state)

      assert_receive {:stream_batch, ^stream,
                      %{messages: [{:websocket_session_updated, closed}]}},
                     2000

      assert closed.status == "closed"
      assert closed.bytes_sent == 12_000
      assert closed.bytes_received == 3_400
      assert closed.messages_sent == 25
      assert closed.messages_received == 15
    end

    # The gap writer stamps these on the row only; the tracked session keeps
    # the 0 and nil it was registered with. The close broadcast built from it
    # cleared "Messages Not Recorded" on the live row until a reload.
    test "carries the row's recording-gap stamps", %{tenant: tenant} do
      attrs = session_attrs(tenant, %{})

      {1, _} =
        AlterneraProxy.TrafficRepo.insert_all("websocket_sessions", [
          WebSocketRecorder.build_db_record(attrs, attrs.connected_at)
        ])

      {1, _} =
        from(s in "websocket_sessions", where: s.id == type(^attrs.id, :binary_id))
        |> AlterneraProxy.TrafficRepo.update_all(
          set: [messages_recording_skipped: 5, recording_stopped_reason: "size_limit"]
        )

      {:noreply, state} =
        WebSocketRecorder.handle_cast({:register_session, attrs}, %{sessions: %{}})

      stream = AlterneraProxy.StreamTypes.websocket_sessions(tenant.id)
      :ok = AlterneraProxy.StreamBuffer.subscribe([stream], self())
      on_exit(fn -> AlterneraProxy.StreamBuffer.unsubscribe(self()) end)

      {:noreply, _state} =
        WebSocketRecorder.handle_cast({:record_close, attrs.session_id, 1000, "normal"}, state)

      assert_receive {:stream_batch, ^stream,
                      %{messages: [{:websocket_session_updated, closed}]}},
                     2000

      assert closed.messages_recording_skipped == 5
      assert closed.recording_stopped_reason == "size_limit"
    end
  end

  describe "the raw row the buffered path inserts" do
    # Nothing else exercises this: `record_session_async/2` only parks the row
    # in ETS, and the insert happens later inside the buffer GenServer, which
    # a sandboxed test does not own. The row bypasses Ash, so a key that is
    # not a column fails at run time rather than at compile time.
    test "inserts and reads back with the connection id intact", %{tenant: tenant} do
      now = DateTime.utc_now()
      attrs = session_attrs(tenant, %{})
      record = WebSocketRecorder.build_db_record(attrs, now)

      assert {1, _} = AlterneraProxy.Repo.insert_all("websocket_sessions", [record])

      row =
        AlterneraProxy.Repo.one!(
          from(s in "websocket_sessions",
            where: s.id == type(^attrs.id, :binary_id),
            select: %{
              session_id: s.session_id,
              status: s.status,
              upstream_url: s.upstream_url,
              inbound_connection_id: type(s.inbound_connection_id, :binary_id)
            }
          )
        )

      assert row.session_id == attrs.session_id
      assert row.status == "connecting"
      assert row.upstream_url == attrs.upstream_url
      assert row.inbound_connection_id == @connection_id
    end
  end

  describe "an inbound connection filter against a buffered session" do
    test "admits a session on that connection", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, @tab <> "&inbound_connection_id=" <> @connection_id)
      render_async(view, 5_000)

      payload = WebSocketRecorder.new_session_payload(session_attrs(tenant, %{}))
      push_live(view, :websocket_sessions, [{:websocket_session_created, payload}])

      assert visible_row_ids(view, @table) == [payload.id]
    end

    test "hides a session on a different connection", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, @tab <> "&inbound_connection_id=" <> @connection_id)
      render_async(view, 5_000)

      payload =
        WebSocketRecorder.new_session_payload(
          session_attrs(tenant, %{inbound_connection_id: @other_connection_id})
        )

      push_live(view, :websocket_sessions, [{:websocket_session_created, payload}])

      assert visible_row_ids(view, @table) == []
    end
  end
end
