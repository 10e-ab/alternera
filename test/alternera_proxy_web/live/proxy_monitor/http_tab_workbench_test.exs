defmodule AlterneraProxyWeb.ProxyMonitor.HttpTabWorkbenchTest do
  @moduledoc """
  The monitor with the Workbench on (a spike, `docs/WORKBENCH_DESIGN.md`):
  the root layout renders the Workbench beside the page, the trace panel's
  "Show trace" is marked for it, and the `?trace=` deep link opens the
  trace there instead of in the page's own modal. With the feature off the
  page is as it was (`http_tab_trace_test.exs`).
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    root = create_http_exchange(tenant, %{url: "https://wbm.example.test/root"})

    child =
      create_http_exchange(tenant, %{
        url: "https://wbm.example.test/child",
        parent_exchange_id: root.id,
        trace_id: root.id
      })

    {:ok, conn: log_in_user(conn, user), root: root, child: child}
  end

  test "the root layout renders the Workbench only with the feature on", %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    assert conn |> get(~p"/monitor") |> html_response(200) =~ ~s(id="workbench")

    set_feature_flag(:workbench_enabled, false)
    refute conn |> get(~p"/monitor") |> html_response(200) =~ ~s(id="workbench")
  end

  test "?trace= opens the trace in the Workbench, not the page's modal", %{conn: conn} = ctx do
    set_feature_flag(:workbench_enabled, true)
    {:ok, view, _html} = live(conn, ~p"/monitor?trace=#{ctx.child.id}")

    # The Workbench is not connected in a page test, so the request waits
    # for it on the client.
    item = "trace:#{ctx.child.id}"
    assert_push_event(view, "workbench:open", %{item: ^item})
    refute has_element?(view, "#trace-modal")
    assert_patch(view)
  end

  test "\"Show trace\" names its item for the Workbench", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, ~p"/monitor")
    render_async(view, 5_000)

    view |> element("[data-row-id='#{ctx.child.id}'] .main-row-content") |> render_click()

    assert has_element?(
             view,
             "#exchange-trace-show-#{ctx.child.id}[data-workbench-open='trace:#{ctx.child.id}']"
           )
  end
end
