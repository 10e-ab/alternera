defmodule AlterneraWeb.PipelinesLive.FlowSummaryTest do
  @moduledoc """
  The flow's Summary (`FlowSummary`): in the sidebar on the pipeline's page,
  a rail in a Workbench tab, with the settings card that opens the settings
  and the only word on whether the pipeline is enabled. What it lists of the
  pipelines around is `FlowOuterHintsTest`'s and `FlowPrivateTest`'s.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SettingsCache

  @summary "#pipeline-flow-summary"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    admin = MaskingFixtures.member(tenant, "tenant_admin")
    {:ok, conn: log_in_user(conn, admin), tenant: tenant, admin: admin}
  end

  defp create_pipeline(tenant, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Parts #{System.unique_integer([:positive])}",
          host_pattern: "parts-#{tenant.id}.example",
          priority: 70,
          implementation: [%{"id" => "up", "type" => "upstream"}]
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp open(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow")
    view
  end

  test "the sidebar has it, and its card opens the settings", %{conn: conn, tenant: tenant} do
    view = open(conn, create_pipeline(tenant))
    render_async(view, 10_000)

    assert has_element?(view, "#{@summary}-panel #pipeline-flow-node-pipeline", "Settings")
    assert has_element?(view, "#{@summary} #pipeline-flow-pipeline-enabled-state", "Enabled")
    assert has_element?(view, "#pipeline-flow-node-pipeline", "Priority 70")
    assert has_element?(view, "#{@summary}-triggers", "None")
    assert has_element?(view, "#{@summary}-api", "No API definition")
    assert has_element?(view, "#{@summary}-responses")
    refute has_element?(view, "#{@summary}-toggle")
    refute has_element?(view, "#pipeline-flow-node-pipeline[aria-current]")

    render_hook(view, "select_node", %{"path" => "pipeline"})
    assert has_element?(view, "#pipeline-flow-node-pipeline[aria-current='true']")
  end

  test "what picks a part opens details that lie folded over the canvas", %{
    conn: conn,
    tenant: tenant
  } do
    view = open(conn, create_pipeline(tenant))

    # `FlowCanvas` folds the column the strip names, and the Settings card
    # outside the canvas opens it by the canvas's id.
    assert has_element?(
             view,
             "#pipeline-flow-details-toggle[data-flow-details-toggle][aria-controls=pipeline-flow-details-column]"
           )

    assert has_element?(
             view,
             "#pipeline-flow-node-pipeline[data-flow-opens-details=pipeline-flow]"
           )

    refute has_element?(view, "#pipeline-flow-details-column #pipeline-flow-details")
    render_hook(view, "select_node", %{"path" => "pipeline"})
    assert has_element?(view, "#pipeline-flow[data-flow-selected=pipeline]")
    assert has_element?(view, "#pipeline-flow-details-column #pipeline-flow-details")

    # Where `detailsOver` (flow_canvas.js) and app.css look for the details:
    # alone in the column, and with tabs beside a picked step's.
    body = "#pipeline-flow .alternera-flow-body"
    assert has_element?(view, "#{body} > .contents > .alternera-flow-details")
    render_hook(view, "select_node", %{"path" => "implementation/0"})
    assert has_element?(view, "#{body} > .alternera-flow-details-tabbed")
  end

  test "its card leaves Tests and Alerts for the settings", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant)

    for tab <- ~w(tests alerts) do
      view = open(conn, pipeline)
      render_hook(view, "details_tab", %{"tab" => tab})
      refute has_element?(view, "#pipeline-flow-pipeline-match")

      view |> element("#pipeline-flow-node-pipeline") |> render_click()
      assert has_element?(view, "#pipeline-flow-pipeline-match")
      assert has_element?(view, "#pipeline-flow-node-pipeline[aria-current='true']")
      assert has_element?(view, "#pipeline-flow-mode-configuration[aria-current]")
    end
  end

  test "what opens a part of the flow unfolds details that lie folded", %{
    conn: conn,
    tenant: tenant
  } do
    view = open(conn, create_pipeline(tenant))
    assert has_element?(view, "[data-flow-slot][data-flow-opens-details=pipeline-flow]")
  end

  test "a switched-off pipeline says so", %{conn: conn, tenant: tenant} do
    view = open(conn, create_pipeline(tenant, %{enabled: false}))
    assert has_element?(view, "#pipeline-flow-pipeline-enabled-state", "Disabled")
  end

  test "Parallel leaves the room to its editors", %{conn: conn, tenant: tenant} do
    view = open(conn, create_pipeline(tenant))
    render_hook(view, "flow_layout", %{"layout" => "parallel"})
    render_async(view, 10_000)
    refute has_element?(view, "#pipeline-flow-node-pipeline")

    render_hook(view, "flow_layout", %{"layout" => "canvas"})
    assert has_element?(view, "#pipeline-flow-node-pipeline")
  end

  test "a Workbench tab has it as a rail, and the pipeline's name above", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = create_pipeline(tenant, %{enabled: false})
    {:ok, view, _html} = live_isolated(conn, AlterneraWeb.WorkbenchLive, session: %{})

    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}"})
    render_async(view, 10_000)
    flow = "#" <> AlterneraWeb.Workbench.item_dom_id("pipeline-flow:#{pipeline.id}") <> "-flow"

    assert has_element?(view, "#{flow}-name", pipeline.name)
    assert has_element?(view, "#{flow}-disabled", "Disabled")
    assert has_element?(view, "aside#{flow}-summary #{flow}-node-pipeline", "Disabled")
    assert has_element?(view, "#{flow}-summary-toggle")
  end
end
