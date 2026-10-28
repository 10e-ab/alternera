defmodule AlterneraProxyWeb.SearchShowConnectionTest do
  @moduledoc """
  The "Show →" button next to a connection id in an expanded exchange pushes a
  `show_connection` event. On the monitor the surrounding LiveComponent handles
  it, but /search renders `http_exchange_details` without a `target`, so the
  event bubbles to SearchLive — which had no clause for it and would crash the
  LiveView. SearchLive now navigates to the monitor's Connections tab.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-show-conn-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  test "inbound connection navigates to the monitor Connections tab", %{
    conn: conn,
    user: user,
    tenant: tenant
  } do
    conn_id = Ecto.UUID.generate()

    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/search")

    render_click(view, "show_connection", %{"connection-id" => conn_id, "type" => "inbound"})

    {path, _flash} = assert_redirect(view)
    assert path =~ "/monitor?"
    assert path =~ "monitor_tab=connections"
    assert path =~ "connection_id=#{conn_id}"
    assert path =~ "connection_subtab=inbound"
    # Tenant is per-tab and lives only in the URL, so it must be carried over
    assert path =~ "tenant_id=#{tenant.id}"
  end

  test "outbound connection selects the outbound subtab", %{conn: conn, user: user} do
    conn_id = Ecto.UUID.generate()

    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/search")

    render_click(view, "show_connection", %{"connection-id" => conn_id, "type" => "outbound"})

    {path, _flash} = assert_redirect(view)
    assert path =~ "connection_subtab=outbound"
  end

  test "a custom search time range is carried to the monitor", %{conn: conn, user: user} do
    conn_id = Ecto.UUID.generate()

    conn = log_in_user(conn, user)

    {:ok, view, _html} =
      live(
        conn,
        "/search?time_range=custom&date_from=2026-08-01T00:00&date_to=2026-08-02T00:00"
      )

    render_click(view, "show_connection", %{"connection-id" => conn_id, "type" => "inbound"})

    {path, _flash} = assert_redirect(view)
    assert path =~ "time_range=custom"
    assert path =~ "date_from=2026-08-01"
    assert path =~ "date_to=2026-08-02"
  end
end
