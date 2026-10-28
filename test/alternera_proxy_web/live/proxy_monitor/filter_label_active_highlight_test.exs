defmodule AlterneraProxyWeb.ProxyMonitor.FilterLabelActiveHighlightTest do
  @moduledoc """
  Filter panel labels turn amber when the filter holds a value, so a user can
  see at a glance which filters are narrowing the view. The Inbound Conn ID
  fields on the WebSocket Sessions and SSL Errors tabs were hand-rolled copies
  of `alternera_filter_text_input` with a hardcoded gray label, so they never
  highlighted.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  @conn_id "019ff1b3-d09b-791e-86d1-4f9145fd58b5"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Filter Label User",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    {:ok, conn: log_in_user(conn, user)}
  end

  defp label_active?(view, text) do
    has_element?(view, "label.text-amber-700", text)
  end

  describe "websocket sessions tab" do
    test "Inbound Conn ID label is gray when empty and amber when set", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket")
      render_async(view, 5_000)

      refute label_active?(view, "Inbound Conn ID")

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=websocket&inbound_connection_id=#{@conn_id}")

      render_async(view, 5_000)

      assert label_active?(view, "Inbound Conn ID")
      # A sibling filter that already worked stays correct
      refute label_active?(view, "Upstream Host")
    end
  end

  describe "ssl errors tab" do
    test "Inbound Conn ID label is gray when empty and amber when set", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=ssl_errors")
      render_async(view, 5_000)

      refute label_active?(view, "Inbound Conn ID")

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=ssl_errors&inbound_connection_id=#{@conn_id}")

      render_async(view, 5_000)

      assert label_active?(view, "Inbound Conn ID")
      refute label_active?(view, "Error Message")
    end
  end
end
