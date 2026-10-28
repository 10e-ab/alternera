defmodule AlterneraProxyWeb.ProxyMonitor.WsSessionsTabLiveUpdateTest do
  @moduledoc """
  Where a live session update lands on the WebSocket Sessions tab.

  The tab never received live sessions until the stream mapping was fixed,
  so its update handler had never run. Once it did, every update, whether a
  create, a connect or a close, was inserted at the top of page 1 if it
  passed the column filters:

    * a close that stopped matching (the "active" status filter) left the
      row on screen as connected;
    * the time range was not checked, so new sessions streamed into a
      custom range that ended in the past;
    * a close of an old session jumped to the top of the page and pushed a
      correct row off it;
    * off page 1, the "N new sessions" banner counted connects and closes
      as new sessions.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxyWeb.ListHelpers

  alias AlterneraProxy.Proxy.WebSocketRecorder
  alias AlterneraProxy.Proxy.WebSocketSession
  alias AlterneraProxy.UUIDv7TestHelper

  @table "#websocket-sessions-stream"
  @tab "/monitor?monitor_tab=websocket&time_range=60"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "WS Live Update User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # A live payload, as the recorder broadcasts it. Not in the database.
  defp payload(tenant, connected_at, overrides \\ %{}) do
    %{
      id: UUIDv7TestHelper.uuid7_from_datetime(connected_at),
      session_id: "session-#{System.unique_integer([:positive])}",
      tenant_id: tenant.id,
      client_ip: "127.0.0.1",
      client_port: 12_345,
      upstream_url: "wss://app.example.test/socket",
      upstream_host: "app.example.test",
      upstream_port: 443,
      protocol: "wss",
      connected_at: connected_at
    }
    |> Map.merge(overrides)
    |> WebSocketRecorder.new_session_payload()
  end

  # A listed session, its id stamped from `connected_at`.
  defp create_session(tenant, connected_at) do
    WebSocketSession
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      session_id: "session-#{System.unique_integer([:positive])}",
      client_ip: "127.0.0.1",
      client_port: 12_345,
      upstream_url: "wss://app.example.test/socket",
      upstream_host: "app.example.test",
      upstream_port: 443,
      protocol: "wss",
      connected_at: connected_at
    })
    |> Ash.Changeset.force_change_attribute(
      :id,
      UUIDv7TestHelper.uuid7_from_datetime(connected_at)
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  describe "a row on the page" do
    test "is removed when a close stops it matching the active filter",
         %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, @tab <> "&ws_status=active")
      render_async(view, 5_000)

      session = payload(tenant, ago(1))
      push_live(view, :websocket_sessions, [{:websocket_session_created, session}])
      assert visible_row_ids(view, @table) == [session.id]

      closed = %{session | status: "closed", disconnected_at: DateTime.utc_now()}
      push_live(view, :websocket_sessions, [{:websocket_session_updated, closed}])

      assert visible_row_ids(view, @table) == []
    end

    test "is replaced in place by an update that still matches", %{conn: conn, tenant: tenant} do
      older = create_session(tenant, ago(120))
      newer = create_session(tenant, ago(60))
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)

      assert visible_row_ids(view, @table) == [newer.id, older.id]

      closed =
        tenant
        |> payload(ago(120), %{id: older.id, session_id: older.session_id})
        |> Map.merge(%{status: "closed", disconnected_at: DateTime.utc_now()})

      push_live(view, :websocket_sessions, [{:websocket_session_updated, closed}])

      assert visible_row_ids(view, @table) == [newer.id, older.id]
    end
  end

  describe "a session not on the page" do
    test "is placed by id, not on top", %{conn: conn, tenant: tenant} do
      older = create_session(tenant, ago(300))
      newer = create_session(tenant, ago(60))
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)

      between = payload(tenant, ago(180))
      push_live(view, :websocket_sessions, [{:websocket_session_updated, between}])

      assert visible_row_ids(view, @table) == [newer.id, between.id, older.id]
    end

    test "older than every row of a full page is left for a later page",
         %{conn: conn, tenant: tenant} do
      rows = for i <- 1..20, do: create_session(tenant, ago(i * 10))
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)

      expected = Enum.map(rows, & &1.id)
      assert visible_row_ids(view, @table) == expected

      old_close =
        tenant
        |> payload(ago(1_800))
        |> Map.merge(%{status: "closed", disconnected_at: DateTime.utc_now()})

      push_live(view, :websocket_sessions, [{:websocket_session_updated, old_close}])

      assert visible_row_ids(view, @table) == expected
    end

    # The client counts `at:` and `limit:` over every child of the stream
    # container; an empty state inside it made the page keep 19 sessions
    # and was removed once enough inserts pushed it past the limit.
    test "new on a full page pushes the oldest row off and keeps the empty state",
         %{conn: conn, tenant: tenant} do
      rows = for i <- 1..20, do: create_session(tenant, ago(i * 10))
      {:ok, view, _html} = live(conn, @tab)
      render_async(view, 5_000)

      fresh = for i <- 1..21, do: payload(tenant, ago(1) |> DateTime.add(i, :millisecond))

      push_live(
        view,
        :websocket_sessions,
        Enum.map(fresh, &{:websocket_session_created, &1})
      )

      assert visible_row_ids(view, @table) ==
               fresh |> Enum.reverse() |> Enum.take(20) |> Enum.map(& &1.id)

      refute Enum.any?(rows, &(&1.id in visible_row_ids(view, @table)))
      assert has_element?(view, "#{@table}-empty")
    end

    test "is not shown when a custom range ended before it connected",
         %{conn: conn, tenant: tenant} do
      from = ago(7_200) |> fmt()
      to = ago(3_600) |> fmt()

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket&time_range=custom&date_from=#{from}&date_to=#{to}"
        )

      render_async(view, 5_000)

      session = payload(tenant, ago(1))
      push_live(view, :websocket_sessions, [{:websocket_session_created, session}])

      assert visible_row_ids(view, @table) == []
    end
  end

  describe "off page 1" do
    test "only a newly created session counts as new", %{conn: conn, tenant: tenant} do
      for i <- 1..21, do: create_session(tenant, ago(i * 10))
      {:ok, view, _html} = live(conn, @tab <> "&ws_page=2")
      render_async(view, 5_000)

      session = payload(tenant, ago(1))
      connected = %{session | status: "connected"}
      closed = %{session | status: "closed", disconnected_at: DateTime.utc_now()}

      push_live(view, :websocket_sessions, [
        {:websocket_session_created, session},
        {:websocket_session_updated, connected},
        {:websocket_session_updated, closed}
      ])

      assert render(view) =~ "1 new session created"
    end
  end

  defp fmt(%DateTime{} = dt), do: dt |> DateTime.to_naive() |> fmt()

  defp fmt(%NaiveDateTime{} = dt),
    do: dt |> NaiveDateTime.truncate(:second) |> NaiveDateTime.to_iso8601()
end
