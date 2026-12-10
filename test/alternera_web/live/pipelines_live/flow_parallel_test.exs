defmodule AlterneraWeb.PipelinesLive.FlowParallelTest do
  @moduledoc """
  The flow's Parallel layout (`FlowParallel`): the pipeline editor in the
  flow's frame, in place of the canvas, on the page and in the Workbench
  tab; Tests and History list above it; Horizontal or Vertical brings the
  canvas back.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.Pipelines.Pipeline
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-parallel-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Parallel #{System.unique_integer([:positive])}",
          host_pattern: "parallel-#{tenant.id}.example.com",
          priority: 50,
          before: [%{"id" => "tag", "plugin" => "rewrite", "settings" => %{}}],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  describe "the page" do
    test "Parallel draws the editor in place of the canvas, its Save at the foot", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      render_hook(view, "select_node", %{"path" => "before/0"})
      refute has_element?(view, "#pipeline-editor-form")

      view |> element("#pipeline-flow-layout-parallel") |> render_click()

      assert has_element?(view, "#pipeline-flow[data-layout='parallel']")
      assert has_element?(view, "#pipeline-flow-parallel #pipeline-editor-form")
      assert has_element?(view, ".alternera-flow-viewport.hidden")
      # The step selected on the canvas is brought into view.
      assert_push_event(view, "pipeline_scroll_to_node", %{key: _key})
      # The editor's footer: Save submits its form.
      assert has_element?(
               view,
               "#pipeline-flow-actions #pipeline-flow-parallel-save[form='pipeline-editor-form']"
             )

      refute has_element?(view, "#pipeline-flow-actions #pipeline-flow-edit")

      # The flow's tabs hold the flow, History and Tests: not in the
      # editor's heading.
      refute has_element?(view, "#pipeline-editor-flow")
      refute has_element?(view, "#pipeline-editor-history")
      refute has_element?(view, "#pipeline-flow-parallel [id$='tests-toggle']")
      assert has_element?(view, "#pipeline-editor[data-forced-collapsed='']")
      # The canvas's switches (wrappers, called pipelines, Inline diff) go.
      refute has_element?(view, "#pipeline-flow-results")
      refute has_element?(view, "#pipeline-flow-calls")
      refute has_element?(view, "#pipeline-flow-no-wrappers")
    end

    test "Tests and History list beside the editor, folding a column; Horizontal brings the canvas back",
         %{
           conn: conn,
           pipeline: pipeline
         } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      view |> element("#pipeline-flow-layout-parallel") |> render_click()

      view |> element("#pipeline-flow-mode [phx-value-tab='history']") |> render_click()
      assert has_element?(view, "#pipeline-flow-history-list")
      assert has_element?(view, "#pipeline-editor-form")
      # Versions, not a run: no Preview.
      assert has_element?(view, "#pipeline-editor[data-forced-collapsed='preview']")

      # Horizontal or Vertical, from the canvas hook.
      render_hook(view, "flow_layout", %{"layout" => "canvas"})
      refute has_element?(view, "#pipeline-editor-form")
      assert has_element?(view, "#pipeline-flow[data-layout='canvas']")
      refute has_element?(view, ".alternera-flow-viewport.hidden")
    end

    test "a read-only editor folds and unfolds its sections", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      reader =
        create_user(%{
          email: "flow-parallel-reader-#{System.unique_integer([:positive])}@example.com",
          current_tenant_id: tenant.id,
          role: :log_viewer
        })

      conn = conn |> recycle() |> log_in_user(reader)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

      # On error has no steps: it starts folded.
      assert has_element?(view, "#pipeline-section-on_error-body.hidden")

      view |> element("#pipeline-section-on_error-collapse") |> render_click()

      refute has_element?(view, "#pipeline-section-on_error-body.hidden")
      refute render(view) =~ "permission"
    end

    test "the step gone into in the editor is selected back on the canvas", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      view |> element("#pipeline-flow-layout-parallel") |> render_click()

      # The `EditingFocus` hook names the node by its step id.
      view
      |> element("#pipeline-editor-form")
      |> render_hook("editing_focus", %{"node" => "tag", "field" => nil})

      render_hook(view, "flow_layout", %{"layout" => "canvas"})
      assert :sys.get_state(view.pid).socket.assigns.flow.selected.path == "before/0"
      assert has_element?(view, "#pipeline-flow-details")
    end

    test "a save in the editor is the flow's: it reads the pipeline again", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      view |> element("#pipeline-flow-layout-parallel") |> render_click()

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"priority" => "70"}})
      |> render_submit()

      assert Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false).priority == 70
      # Still in Parallel, on the saved pipeline.
      assert has_element?(view, "#pipeline-editor-form")
      assert :sys.get_state(view.pid).socket.assigns.flow.pipeline.priority == 70
    end

    test "typing in a label's value turns Save on, without leaving the field", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      pipeline
      |> Ash.Changeset.for_update(:update, %{labels: %{"app" => "shop"}})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      view |> element("#pipeline-flow-layout-parallel") |> render_click()
      assert has_element?(view, "#pipeline-flow-parallel-save[disabled]")

      view
      |> element("#pipeline-editor-form input[name='label_value_app']")
      |> render_keyup(%{"key" => "app", "value" => "shops"})

      render(view)
      refute has_element?(view, "#pipeline-flow-parallel-save[disabled]")
    end

    test "a new pipeline and an earlier revision offer no Parallel", %{
      conn: conn,
      pipeline: pipeline,
      tenant: tenant
    } do
      pipeline
      |> Ash.Changeset.for_update(:update, %{priority: 60})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?revision=1")
      refute has_element?(view, "#pipeline-flow-layout-parallel")
    end

    test "the version history a test's history row opens can be closed", %{
      conn: conn,
      pipeline: pipeline
    } do
      Alternera.Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Alternera.Licensing.configured_features()), %{version_history: true})
      )

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      view |> element("#pipeline-flow-layout-parallel") |> render_click()

      # A test's history row's Changes (`TestsPanel`'s `tests_show_version`).
      view
      |> with_target("[id^='pipeline-editor-component-']")
      |> render_click("tests_show_version", %{"version" => Ecto.UUID.generate()})

      assert has_element?(view, "#pipeline-editor-history-panel")

      view |> element("#pipeline-editor-history-close") |> render_click()

      refute has_element?(view, "#pipeline-editor-history-panel")
    end
  end

  describe "the Workbench tab" do
    setup do
      set_feature_flag(:workbench_enabled, true)
      raise_module_level(WorkbenchLive, :info)
      :ok
    end

    test "Parallel draws the editor in the tab, its Save in the Workbench's footer", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})

      key = "pipeline-flow:#{pipeline.id}"
      flow = "#" <> Workbench.item_dom_id(key) <> "-flow"
      render_hook(view, "open", %{"item" => key})

      view |> element("#{flow}-layout-parallel") |> render_click()

      assert has_element?(view, "#{flow}-parallel #p0-pipeline-editor-form")
      assert has_element?(view, "#{flow}-parallel-save[form='p0-pipeline-editor-form']")

      # Back to the canvas (the hook pushes it to the tab's component).
      view |> element(flow) |> render_hook("flow_layout", %{"layout" => "canvas"})
      refute has_element?(view, "#{flow}-parallel")
    end

    test "a save leaves nothing unsaved: Save turns off, and closing asks nothing", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})

      key = "pipeline-flow:#{pipeline.id}"
      flow = "#" <> Workbench.item_dom_id(key) <> "-flow"
      render_hook(view, "open", %{"item" => key})
      view |> element("#{flow}-layout-parallel") |> render_click()

      form = "#{flow}-parallel #p0-pipeline-editor-form"
      view |> form(form, %{"pipeline" => %{"priority" => "70"}}) |> render_change()
      assert has_element?(view, "#{flow}-parallel-save:not([disabled])")

      view |> form(form, %{"pipeline" => %{"priority" => "70"}}) |> render_submit()
      assert Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false).priority == 70

      # The session's messages arrive after the event's own render.
      render(view)
      render(view)

      assert has_element?(view, "#{flow}-parallel-save[disabled]")
      render_hook(view, "close", %{"key" => key})
      refute has_element?(view, "#{flow}-close-warning")
      refute has_element?(view, flow)
    end

    test "a save while the closing question is up takes the question away", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})

      key = "pipeline-flow:#{pipeline.id}"
      flow = "#" <> Workbench.item_dom_id(key) <> "-flow"
      render_hook(view, "open", %{"item" => key})
      view |> element("#{flow}-layout-parallel") |> render_click()

      form = "#{flow}-parallel #p0-pipeline-editor-form"
      view |> form(form, %{"pipeline" => %{"priority" => "70"}}) |> render_change()
      render(view)
      render_hook(view, "close", %{"key" => key})
      assert has_element?(view, "#{flow}-close-warning")

      # The editor's form is still there: Enter in a field submits it.
      view |> form(form, %{"pipeline" => %{"priority" => "70"}}) |> render_submit()
      render(view)
      render(view)

      refute has_element?(view, "#{flow}-close-warning")
    end
  end
end
