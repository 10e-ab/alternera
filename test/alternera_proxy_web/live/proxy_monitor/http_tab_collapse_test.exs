defmodule AlterneraProxyWeb.ProxyMonitor.HttpTabCollapseTest do
  @moduledoc """
  Collapsing an expanded exchange row must always re-render the row — panel
  visibility is server-rendered inline style, so a collapse that skips the
  stream re-insert leaves the panel open with a closed chevron.

  The historical failure mode: every data reload (Refresh, tab re-visit,
  resume-from-pause) kept `expanded_rows` but reset `expanded_exchange_cache`,
  and the collapse path treated a cache miss as "pending row" and did nothing.
  The first collapse click after any reload was then a visual no-op, and the
  second click re-expanded — three clicks to close a row.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Collapse User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    exchange = create_http_exchange(tenant, %{url: "https://collapse.example.test/api/ping"})

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user, exchange: exchange}
  end

  defp toggle_row(view, exchange_id) do
    view
    |> element("[data-row-id='#{exchange_id}'] .main-row-content")
    |> render_click()
  end

  defp row_expanded?(view, exchange_id) do
    has_element?(view, "[data-row-id='#{exchange_id}'][data-expanded]")
  end

  test "expand then collapse closes the row on the first click", %{
    conn: conn,
    exchange: exchange
  } do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    refute row_expanded?(view, exchange.id)

    toggle_row(view, exchange.id)
    assert row_expanded?(view, exchange.id)

    toggle_row(view, exchange.id)
    refute row_expanded?(view, exchange.id)
  end

  test "collapse still works on the first click after a refresh reload", %{
    conn: conn,
    exchange: exchange
  } do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    toggle_row(view, exchange.id)
    assert row_expanded?(view, exchange.id)

    # Refresh reloads the data while keeping the row expanded (this is the
    # path that used to drop the collapse cache and break the next click).
    view
    |> element("button[phx-click='refresh']")
    |> render_click()

    # The refresh defers the reload through the parent LiveView; force the
    # round-trips so it completes before we collapse.
    render(view)
    assert row_expanded?(view, exchange.id)

    toggle_row(view, exchange.id)
    refute row_expanded?(view, exchange.id)
  end

  # Same shape as the other monitor tests' fixture: a completed exchange row
  # the list query can load.
  defp create_http_exchange(tenant, attrs) do
    default_attrs = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://example.com",
      status_code: 200,
      response_time_us: 100,
      client_ip: "127.0.0.1",
      request_headers: %{"user-agent" => "test-client"},
      response_headers: %{"content-type" => "application/json"},
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now()
    }

    attrs = Map.merge(default_attrs, attrs)

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
