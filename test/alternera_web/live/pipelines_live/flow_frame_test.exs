defmodule AlterneraWeb.PipelinesLive.FlowFrameTest do
  @moduledoc """
  Where the flow's controls stand (`FlowFrame`): on the page in the
  sidebar, the page's bar, over the canvas and at the foot; in a Workbench
  tab in rows of its own.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias AlterneraWeb.PipelinesLive.FlowFrame

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "orders #{System.unique_integer([:positive])}",
          host_pattern: "h#{System.unique_integer([:positive])}.example",
          priority: 100,
          implementation: [
            %{"id" => "ok", "plugin" => "respond", "settings" => %{"status" => 200}}
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!()

    {:ok, conn: log_in_user(conn, admin), pipeline: pipeline}
  end

  test "the page has each control in its place", %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

    for section <- ~w(configuration tests alerts executions history) do
      assert has_element?(view, "#app-sidebar #pipeline-flow-mode-#{section}")
    end

    assert has_element?(view, "#page-bar h1", pipeline.name)
    assert has_element?(view, "#page-bar a[href='/pipelines']", "Pipelines")

    for control <- ~w(layout inputs-button send-request) do
      assert has_element?(view, "#page-bar #pipeline-flow-#{control}")
    end

    assert has_element?(view, ".alternera-flow-viewport #pipeline-flow-toolbar")
    assert has_element?(view, "#pipeline-flow-toolbar [data-flow-toolbar-grip][aria-label]")
    assert has_element?(view, "#pipeline-flow-foot #pipeline-flow-saved-revision")
    refute has_element?(view, "#pipeline-flow .alternera-flow-header")
  end

  test "the switch, Inputs and Send request stay in the bar in every layout",
       %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

    for layout <- ~w(parallel text) do
      view |> element("#page-bar #pipeline-flow-layout-#{layout}") |> render_click()
      assert has_element?(view, "#pipeline-flow[data-layout=#{layout}]")
      assert has_element?(view, "#page-bar #pipeline-flow-layout")
      assert has_element?(view, "#page-bar #pipeline-flow-send-request")
      assert has_element?(view, "#page-bar #pipeline-flow-inputs-button[disabled][title]")
      # No canvas, so nothing to zoom.
      refute has_element?(view, "#pipeline-flow-toolbar")
      assert has_element?(view, "#pipeline-flow-foot #pipeline-flow-saved-revision")
    end
  end

  test "Show counts what is on and stays open while its switches are flipped",
       %{conn: conn, pipeline: pipeline} do
    wrapper =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: pipeline.tenant_id,
          name: "wrapper #{System.unique_integer([:positive])}",
          host_pattern: pipeline.host_pattern,
          priority: 50,
          implementation: [%{"id" => "next", "type" => "continue"}]
        },
        authorize?: false,
        tenant: pipeline.tenant_id
      )
      |> Ash.create!()

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    assert has_element?(view, "#pipeline-flow-show", "0 of 1")

    view |> element("[data-actions-keep-open] #pipeline-flow-wrappers") |> render_click()
    assert has_element?(view, "#pipeline-flow-show", "1 of 1")
    assert has_element?(view, "#pipeline-flow", wrapper.name)
  end

  test "a new pipeline's sections say why they are off", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")

    for section <- ~w(tests alerts executions history) do
      assert has_element?(view, "#pipeline-flow-mode-#{section}[disabled][title*='new pipeline']")
    end
  end

  test "a Workbench tab has the sections and the switch in a row of its own",
       %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live_isolated(conn, AlterneraWeb.WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
    key = "pipeline-flow:#{pipeline.id}"
    render_hook(view, "open", %{"item" => key})
    render_async(view, 5_000)
    flow = "#" <> AlterneraWeb.Workbench.item_dom_id(key) <> "-flow"

    assert has_element?(
             view,
             "#{flow} .alternera-flow-header #{flow}-mode-configuration[role=radio][aria-checked=true]"
           )

    assert has_element?(view, "#{flow} .alternera-flow-header #{flow}-layout")
    assert has_element?(view, "#{flow} .alternera-flow-viewport #{flow}-toolbar")
    assert has_element?(view, "#{flow} #{flow}-saved-revision")
  end

  test "before the flow is read, every section is there and none can be picked" do
    sections = FlowFrame.sections(nil)
    assert Enum.map(sections, & &1.id) == ~w(configuration tests alerts executions history)
    assert Enum.all?(sections, & &1.disabled)
  end
end
