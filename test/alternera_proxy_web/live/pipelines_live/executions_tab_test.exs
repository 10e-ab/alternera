defmodule AlterneraProxyWeb.PipelinesLive.ExecutionsTabTest do
  @moduledoc """
  Coverage for the Executions tab on the Pipelines page:

    * Tab bar renders with Pipelines | Executions, Pipelines is the default tab.
    * `?pipelines_tab=executions` shows the executions view and hides the pipelines view.
    * Clicking the Executions tab patches `pipelines_tab=executions` into the URL.
    * `pipelines_exchange_id` deep links pre-fill the exchange filter.
    * The Refresh button (#pipeline-executions-refresh) reloads without crashing.
    * Old `monitor_tab=applied_pipelines` deep links redirect here.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "R1",
      host_pattern: "a.example.com",
      priority: 10
    })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "default view shows the Pipelines tab with tab navigation", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines")
    render_async(view, 5_000)

    assert has_element?(view, "#pipelines-tabs")
    assert has_element?(view, "#pipelines-filter-form")
    refute has_element?(view, "#pipeline-executions-tab")
  end

  test "pipelines_tab=executions shows the executions view and hides the pipelines view", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions")
    html = render_async(view, 5_000)

    assert has_element?(view, "#pipeline-executions-tab")
    assert has_element?(view, "#pipeline-executions-filter-form")
    assert has_element?(view, "#pipeline-executions-refresh")
    refute has_element?(view, "#pipelines-filter-form")
    assert html =~ "No pipeline executions to display"
  end

  test "switching to the Executions tab patches pipelines_tab into the URL", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines")
    render_async(view, 5_000)

    view
    |> element("#pipelines-tabs button[phx-value-tab='executions']")
    |> render_click()

    path = assert_patch(view)
    assert path =~ "pipelines_tab=executions"
    assert has_element?(view, "#pipeline-executions-tab")
  end

  test "switching back to the Pipelines tab drops pipelines_tab from the URL", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions")
    render_async(view, 5_000)

    view
    |> element("#pipelines-tabs button[phx-value-tab='pipelines']")
    |> render_click()

    path = assert_patch(view)
    refute path =~ "pipelines_tab"
    assert has_element?(view, "#pipelines-filter-form")
    refute has_element?(view, "#pipeline-executions-tab")
  end

  test "pipelines_exchange_id deep link pre-fills the exchange filter", %{conn: conn} do
    exchange_id = Ecto.UUID.generate()

    {:ok, view, _html} =
      live(conn, "/pipelines?pipelines_tab=executions&pipelines_exchange_id=#{exchange_id}")

    assert has_element?(
             view,
             "#pipeline-executions-filter-form input[name='pipelines_filters[exchange_id]'][value='#{exchange_id}']"
           )
  end

  test "Refresh button reloads the executions list", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions")
    render_async(view, 5_000)

    view
    |> element("#pipeline-executions-refresh")
    |> render_click()

    assert has_element?(view, "#pipeline-executions-tab")
  end

  test "old monitor applied_pipelines deep links redirect to the executions tab", %{conn: conn} do
    exchange_id = Ecto.UUID.generate()

    assert {:error, {:live_redirect, %{to: to}}} =
             live(
               conn,
               "/monitor?monitor_tab=applied_pipelines&pipelines_exchange_id=#{exchange_id}"
             )

    assert to =~ "/pipelines?"
    assert to =~ "pipelines_tab=executions"
    assert to =~ "pipelines_exchange_id=#{exchange_id}"
  end

  test "the monitor no longer offers a tab of pipeline executions", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")
    html = render_async(view, 5_000)

    assert has_element?(view, "#monitor-tabs")
    refute html =~ "Applied Rules"
  end
end
