defmodule ReactiveProxyWeb.ProxyMonitor.WsSessionsTabAliveWindowTest do
  @moduledoc """
  The WebSocket Sessions tab's time range selects sessions that were ALIVE
  during the window, not sessions that CONNECTED during it.

  A session's id is a UUIDv7, so it encodes the connect instant and nothing
  else. Filtering on the id alone made a WebSocket disappear from this tab the
  moment it outlived the selected range — the normal case for a WebSocket,
  which is what the tab exists to show. The messages tab kept listing that
  session's traffic throughout, because every message row carries a fresh id,
  so the two tabs contradicted each other.

  Both the Ash list query and the raw Ecto statistics query are covered: they
  window independently and have to agree.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Ecto.Query
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Proxy.WebSocketSession

  # A one hour window, the tab's default.
  @tab "/monitor?monitor_tab=websocket&time_range=60"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "WS Alive Window User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # The id is stamped from `connected_at`, because that is what the window
  # filters on — leaving it to insert time would place every row inside the
  # window and make these assertions vacuous.
  defp create_session(tenant, host, connected_at, opts \\ []) do
    session =
      WebSocketSession
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        session_id: "session-#{host}",
        client_ip: "127.0.0.1",
        client_port: 12_345,
        upstream_url: "wss://#{host}/socket",
        upstream_host: host,
        upstream_port: 443,
        protocol: "wss",
        connected_at: connected_at
      })
      |> Ash.Changeset.force_change_attribute(:id, uuid_at(connected_at))
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    case Keyword.get(opts, :disconnected_at) do
      nil ->
        session

      %DateTime{} = at ->
        # Written directly: `:close_session` stamps `disconnected_at` with
        # `DateTime.utc_now/0` (which beats a forced attribute and would drag
        # every closed session into the window), and the generic `:update`
        # accepts neither field.
        {1, _} =
          from(s in "websocket_sessions",
            where: s.id == type(^session.id, :binary_id),
            where: s.tenant_id == type(^tenant.id, :binary_id)
          )
          |> ReactiveProxy.Repo.update_all(
            set: [status: "closed", disconnected_at: DateTime.to_naive(at)]
          )

        session
    end
  end

  defp total_sessions(html) do
    [[_, count]] = Regex.scan(~r/Total Sessions\s*<\/div>\s*<div[^>]*>\s*(\d+)/, html)
    String.to_integer(count)
  end

  defp active_sessions(html) do
    [[_, count]] = Regex.scan(~r/Active Sessions\s*<\/div>\s*<div[^>]*>\s*(\d+)/, html)
    String.to_integer(count)
  end

  describe "a session that connected before the window" do
    test "is listed while it is still open", %{conn: conn, tenant: tenant} do
      create_session(tenant, "stillopen.example.test", hours_ago(3))

      {:ok, _view, html} = live(conn, @tab)

      assert html =~ "stillopen.example.test"
    end

    test "is listed when it closed inside the window", %{conn: conn, tenant: tenant} do
      create_session(tenant, "closedinside.example.test", hours_ago(3),
        disconnected_at: minutes_ago(5)
      )

      {:ok, _view, html} = live(conn, @tab)

      assert html =~ "closedinside.example.test"
    end

    test "is not listed when it closed before the window", %{conn: conn, tenant: tenant} do
      create_session(tenant, "closedbefore.example.test", hours_ago(3),
        disconnected_at: hours_ago(2)
      )

      {:ok, _view, html} = live(conn, @tab)

      refute html =~ "closedbefore.example.test"
    end
  end

  describe "the statistics panel" do
    test "counts the long-running session the list shows", %{conn: conn, tenant: tenant} do
      create_session(tenant, "stillopen.example.test", hours_ago(3))

      create_session(tenant, "closedinside.example.test", hours_ago(3),
        disconnected_at: minutes_ago(5)
      )

      create_session(tenant, "closedbefore.example.test", hours_ago(3),
        disconnected_at: hours_ago(2)
      )

      {:ok, _view, html} = live(conn, @tab)

      assert total_sessions(html) == 2
    end

    test "reports a socket open since before the window as active", %{conn: conn, tenant: tenant} do
      create_session(tenant, "stillopen.example.test", hours_ago(3))

      {:ok, _view, html} = live(conn, @tab)

      assert active_sessions(html) == 1
    end
  end

  defp hours_ago(n), do: DateTime.add(DateTime.utc_now(), -n * 3600, :second)
  defp minutes_ago(n), do: DateTime.add(DateTime.utc_now(), -n * 60, :second)

  # A random UUIDv7 dated at `dt`: the timestamp prefix `from_datetime/1`
  # gives, the random bits of a fresh id. `from_datetime/1` alone is the
  # millisecond's lowest id, the same for every caller in that millisecond —
  # rows created back to back collide on the primary key, and the partitions
  # are shared by every async test.
  defp uuid_at(dt) do
    String.slice(UUIDv7.from_datetime(dt), 0, 14) <>
      String.slice(Ash.UUIDv7.generate(), 14..-1//1)
  end
end
