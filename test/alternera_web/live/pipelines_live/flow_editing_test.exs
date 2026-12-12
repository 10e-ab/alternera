defmodule AlterneraWeb.PipelinesLive.FlowEditingTest do
  @moduledoc """
  The flow view as an editor (`PipelinesLive.FlowEditing`,
  `FlowEvents`, `FlowPipelinePanel`): the Pipeline settings, Edit, the
  draft's changes, Save, Discard and Done; what a link opens; unsaved
  changes; and a save made elsewhere.

  The rest of the flow as an editor is in
  `AlterneraWeb.PipelinesLive.FlowEditingStepsTest` (adding, moving and
  removing steps) and `AlterneraWeb.PipelinesLive.FlowEditingSettingsTest`
  (the boxes, a container's settings, renames, a refused save, the linked
  exchange, the quiet participant); the three share
  `AlterneraWeb.FlowEditingHelpers` and run side by side.

  Each test's editing session is keyed by its own pipeline, and it carries
  its opener's `$callers` (sandbox connection, gate override, settings-cache
  instance), so the application's supervisor and registry are shared
  without one test seeing another's.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import AlterneraWeb.FlowEditingHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions

  setup :setup_flow_editing

  test "Configuration opens in edit mode, with no Edit to press", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = open(conn, pipeline)

    assert has_element?(view, "#pipeline-flow[data-editing=true]")
    assert has_element?(view, "#pipeline-flow-edit-bar", "No unsaved changes")
    refute has_element?(view, "#pipeline-flow-edit")
  end

  test "a field changed in edit mode goes into the draft, not the pipeline",
       %{conn: conn, pipeline: pipeline, tenant: tenant, key: key} do
    view = conn |> open(pipeline) |> edit()
    assert has_element?(view, "#pipeline-flow-edit-bar", "No unsaved changes")

    set_name(view, "Renamed in the flow")

    assert draft_document(key)["name"] == "Renamed in the flow"
    assert stored(tenant, pipeline).name == pipeline.name
    assert has_element?(view, "#pipeline-flow-edit-changes", "1 unsaved change")
  end

  test "numeric fields are stored as numbers", %{conn: conn, pipeline: pipeline, key: key} do
    view = conn |> open(pipeline) |> edit()

    view
    |> element("#pipeline-flow-pipeline-form")
    |> render_change(%{
      "_target" => ["pipeline", "priority"],
      "pipeline" => %{"priority" => " 75 "}
    })

    assert draft_document(key)["priority"] == 75
  end

  test "Save writes the draft to the pipeline", %{conn: conn, pipeline: pipeline, tenant: tenant} do
    view = conn |> open(pipeline) |> edit()
    set_name(view, "Saved from the flow")

    view |> element("#pipeline-flow-edit-save") |> render_click()

    assert stored(tenant, pipeline).name == "Saved from the flow"
    assert has_element?(view, "#pipeline-flow-edit-inline-notice", "Saved.")
    assert has_element?(view, "#pipeline-flow-edit-bar", "No unsaved changes")
  end

  test "Discard drops the draft's changes", %{
    conn: conn,
    pipeline: pipeline,
    tenant: tenant,
    key: key
  } do
    view = conn |> open(pipeline) |> edit()
    set_name(view, "Thrown away")

    view |> element("#pipeline-flow-edit-discard") |> render_click()

    assert draft_document(key)["name"] == pipeline.name
    assert stored(tenant, pipeline).name == pipeline.name
    assert has_element?(view, "#pipeline-flow-edit-bar", "No unsaved changes")
  end

  test "labels are added and removed in the draft", %{conn: conn, pipeline: pipeline, key: key} do
    view = conn |> open(pipeline) |> edit()

    view
    |> element("#pipeline-flow-pipeline-add-label")
    |> render_submit(%{"label" => %{"key" => "tier", "value" => "gold"}})

    assert draft_document(key)["labels"] == %{"team" => "core", "tier" => "gold"}

    view
    |> element(~s|#pipeline-flow-pipeline-label-team button[phx-click="flow_remove_label"]|)
    |> render_click()

    assert draft_document(key)["labels"] == %{"tier" => "gold"}
  end

  test "another tab leaves edit mode and keeps the draft, Configuration edits it again",
       %{conn: conn, pipeline: pipeline, key: key} do
    view = conn |> open(pipeline) |> edit()
    set_name(view, "Kept for later")

    view |> element("#pipeline-flow-mode-executions") |> render_click()
    refute has_element?(view, "#pipeline-flow-edit-bar")
    assert draft_document(key)["name"] == "Kept for later"

    view |> element("#pipeline-flow-mode [phx-value-tab='configuration']") |> render_click()
    assert has_element?(view, "#pipeline-flow-edit-changes", "1 unsaved change")
  end

  test "a change outside edit mode is dropped", %{conn: conn, pipeline: pipeline, key: key} do
    view = open(conn, pipeline)
    view |> element("#pipeline-flow-mode-executions") |> render_click()
    render_hook(view, "flow_remove_label", %{"key" => "team"})

    assert Sessions.lookup(key) == nil or draft_document(key)["labels"] == %{"team" => "core"}
  end

  describe "what a link opens" do
    test "?edit=true, the list's pen, opens edit mode, on Configuration", ctx do
      {:ok, view, _html} =
        live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow?edit=true")

      assert has_element?(view, "#pipeline-flow-edit-save")
      assert has_element?(view, "#pipeline-flow[data-editing=true]")
    end

    test "an exchange's link opens Executions, read-only; Configuration then edits", ctx do
      exchange = Ecto.UUID.generate()

      {:ok, view, _html} =
        live(
          ctx.conn,
          ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{exchange}&pipeline_tab=executions"
        )

      assert has_element?(view, "#pipeline-flow-mode button[aria-checked=true]", "Executions")
      refute has_element?(view, "#pipeline-flow[data-editing=true]")

      view |> element("#pipeline-flow-mode [phx-value-tab='configuration']") |> render_click()
      assert has_element?(view, "#pipeline-flow[data-editing=true]")
    end

    test "in the Workbench the pen edits, also in a tab already open, an exchange's link reads",
         ctx do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})

      render_hook(view, "init", %{
        "url" => "http://localhost/pipelines?pipeline_tab=tests",
        "stored" => nil
      })

      id = ctx.pipeline.id
      key = "pipeline-flow:#{id}"
      flow = "#" <> AlterneraWeb.Workbench.item_dom_id(key) <> "-flow"

      item = "#{key}?exchange=#{Ecto.UUID.generate()}&pipeline_tab=executions"
      render_hook(view, "open", %{"item" => item})
      assert has_element?(view, flow)
      assert has_element?(view, "#{flow}-mode button[aria-checked=true]", "Executions")
      refute has_element?(view, "#{flow}[data-editing=true]")

      render_hook(view, "open", %{"item" => "#{key}?edit=true"})
      assert has_element?(view, "#{flow}[data-editing=true]")
      assert has_element?(view, "#{flow}-mode button[aria-checked=true]", "Configuration")
    end
  end

  describe "unsaved changes" do
    setup ctx do
      set_feature_flag(:workbench_enabled, true)
      # A discarded draft's session is read after its page has left it: kept
      # past the test config's 100 ms idle stop for this test's sessions only.
      Alternera.ScopedEnv.put_test_override(:editing_idle_ms, 60_000)
      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})

      key = "pipeline-flow:#{ctx.pipeline.id}"
      flow = "#" <> AlterneraWeb.Workbench.item_dom_id(key) <> "-flow"
      render_hook(view, "open", %{"item" => "#{key}?edit=true"})

      {:ok, wb: view, tab: key, flow: flow}
    end

    defp change(view, flow) do
      view |> element(flow) |> render_hook("select_node", %{"path" => "pipeline"})

      view
      |> element("#{flow}-pipeline-form")
      |> render_change(%{
        "_target" => ["pipeline", "name"],
        "pipeline" => %{"name" => "Renamed"}
      })
    end

    test "without changes the tab closes at once", %{wb: view, tab: tab, flow: flow} do
      render_hook(view, "close", %{"key" => tab})
      refute has_element?(view, flow)
    end

    test "with changes Close asks; Keep editing goes back to them",
         %{wb: view, tab: tab, flow: flow} do
      change(view, flow)
      assert has_element?(view, "#{flow}-edit-unsaved[phx-hook=UnsavedGuard]")

      render_hook(view, "close", %{"key" => tab})
      assert has_element?(view, "#{flow}-close-warning")

      view |> element("#{flow}-close-stay") |> render_click()
      refute has_element?(view, "#{flow}-close-warning")
      assert has_element?(view, "#{flow}-edit-save")
    end

    test "Save and close saves", ctx do
      %{wb: view, tab: tab, flow: flow} = ctx
      change(view, flow)
      render_hook(view, "close", %{"key" => tab})
      view |> element("#{flow}-close-save") |> render_click()

      refute has_element?(view, flow)
      assert stored(ctx.tenant, ctx.pipeline).name == "Renamed"
    end

    test "Discard and close drops the changes", ctx do
      %{wb: view, tab: tab, flow: flow} = ctx
      change(view, flow)
      render_hook(view, "close", %{"key" => tab})
      view |> element("#{flow}-close-discard") |> render_click()

      refute has_element?(view, flow)
      assert stored(ctx.tenant, ctx.pipeline).name == ctx.pipeline.name
      refute draft_document(ctx.key)["name"] == "Renamed"
    end

    test "on another tab closing still asks", %{wb: view, tab: tab, flow: flow} do
      change(view, flow)
      view |> element("#{flow}-mode-executions") |> render_click()

      render_hook(view, "close", %{"key" => tab})
      assert has_element?(view, flow)
      assert has_element?(view, "#{flow}-close-discard")
    end
  end

  # An agent's or another editor's save while the flow is open in the
  # Workbench, which hears of it on the tenant's topic (and, in edit mode,
  # through the draft too).
  describe "a save made elsewhere" do
    setup ctx do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})

      key = "pipeline-flow:#{ctx.pipeline.id}"
      flow = "#" <> AlterneraWeb.Workbench.item_dom_id(key) <> "-flow"

      {:ok, wb: view, flow: flow, item: key}
    end

    defp open_tab(%{wb: view, item: item}, query \\ "?edit=true"),
      do: render_hook(view, "open", %{"item" => item <> query})

    defp rename(view, flow, name) do
      view
      |> element("#{flow}-pipeline-form")
      |> render_change(%{"_target" => ["pipeline", "name"], "pipeline" => %{"name" => name}})
    end

    defp save_elsewhere(ctx, description, actor \\ nil) do
      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{description: description})
      |> Ash.update!(actor: actor || other_editor(ctx))
    end

    defp other_editor(ctx) do
      create_user(%{
        email: "other-editor-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: ctx.tenant.id,
        role: :tenant_admin
      })
    end

    # The draft's follow, then the flow's own (`schedule_follow/1`).
    defp settle(view) do
      Process.sleep(Application.get_env(:alternera, :flow_follow_draft_ms) + 100)
      render(view)
    end

    test "with nothing unsaved, the flow shows the saved pipeline and says so", ctx do
      %{wb: view, flow: flow} = ctx
      open_tab(ctx)
      view |> element(flow) |> render_hook("select_node", %{"path" => "pipeline"})

      # Changed and put back: the draft has written, and holds nothing.
      rename(view, flow, "Renamed")
      rename(view, flow, ctx.pipeline.name)
      assert has_element?(view, "#{flow}-edit-changes", "No unsaved changes")

      save_elsewhere(ctx, "Saved by an agent")
      settle(view)

      # Named by the address as written, with no capital forced on it.
      assert has_element?(
               view,
               "#{flow}-edit-inline-notice",
               ~r/other-editor-\d+@example\.com saved this pipeline: this is the saved/
             )

      assert has_element?(view, "#{flow}-edit-changes", "No unsaved changes")
      refute has_element?(view, "#{flow}-edit-diverged")
      assert draft_document(ctx.key)["description"] == "Saved by an agent"

      assert view |> element("#{flow}-pipeline-form textarea") |> render() =~
               "Saved by an agent"
    end

    test "the user's own save on another page says so", ctx do
      %{wb: view, flow: flow} = ctx
      open_tab(ctx)

      save_elsewhere(ctx, "Saved in another tab", ctx.user)
      settle(view)

      assert has_element?(
               view,
               "#{flow}-edit-inline-notice",
               "You saved this pipeline on another page"
             )
    end

    test "with unsaved changes, the edit bar says so and leads to the question", ctx do
      %{wb: view, flow: flow} = ctx
      open_tab(ctx)
      view |> element(flow) |> render_hook("select_node", %{"path" => "pipeline"})
      rename(view, flow, "Renamed")

      save_elsewhere(ctx, "Saved by an agent")
      settle(view)

      assert has_element?(
               view,
               "#{flow}-edit-diverged",
               ~r/other-editor-\d+@example\.com saved this pipeline after/
             )

      assert has_element?(view, "#{flow}-edit-diverged-take-theirs")
      assert has_element?(view, "#{flow}-edit-diverged-overwrite")
      assert draft_document(ctx.key)["name"] == "Renamed"
      refute has_element?(view, "#{flow}-edit-notice")
    end

    test "Take theirs asks, then drops the draft's changes and stays on the canvas", ctx do
      %{wb: view, flow: flow} = ctx
      open_tab(ctx)
      view |> element(flow) |> render_hook("select_node", %{"path" => "pipeline"})
      rename(view, flow, "Renamed")

      save_elsewhere(ctx, "Saved by an agent")
      settle(view)

      view |> element("#{flow}-edit-diverged-take-theirs") |> render_click()
      assert has_element?(view, "#{flow}-edit-diverged-resolve-confirm", "will be lost")
      assert draft_document(ctx.key)["name"] == "Renamed"

      view |> element("#{flow}-edit-diverged-take-theirs-confirm") |> render_click()
      settle(view)

      refute has_element?(view, "#{flow}-edit-diverged")
      refute draft_document(ctx.key)["name"] == "Renamed"
      assert has_element?(view, "#{flow}-layout-parallel[aria-checked='false']")
      assert has_element?(view, "#{flow}-edit-inline-notice", "Took the saved pipeline")
    end

    test "a question left open is forgotten once the divergence is resolved elsewhere", ctx do
      %{wb: view, flow: flow} = ctx
      open_tab(ctx)
      view |> element(flow) |> render_hook("select_node", %{"path" => "pipeline"})
      rename(view, flow, "Renamed")

      save_elsewhere(ctx, "Saved by an agent")
      settle(view)
      view |> element("#{flow}-edit-diverged-overwrite") |> render_click()
      assert has_element?(view, "#{flow}-edit-diverged-overwrite-confirm")

      # Taken elsewhere (the editor's callout), not through the canvas row.
      pid = Sessions.lookup(ctx.key)
      participant = Session.participant_of(pid, ctx.user, 1_000)
      {:ok, _} = Session.resolve_divergence(pid, participant, :take_theirs)
      settle(view)
      refute has_element?(view, "#{flow}-edit-diverged")

      rename(view, flow, "Renamed again")
      save_elsewhere(ctx, "Saved by an agent again")
      settle(view)

      assert has_element?(view, "#{flow}-edit-diverged-overwrite")
      refute has_element?(view, "#{flow}-edit-diverged-overwrite-confirm")
    end

    test "Overwrite asks, then saves the draft over the other save", ctx do
      %{wb: view, flow: flow} = ctx
      open_tab(ctx)
      view |> element(flow) |> render_hook("select_node", %{"path" => "pipeline"})
      rename(view, flow, "Renamed")

      save_elsewhere(ctx, "Saved by an agent")
      settle(view)

      view |> element("#{flow}-edit-diverged-overwrite") |> render_click()
      view |> element("#{flow}-edit-diverged-resolve-cancel") |> render_click()
      assert has_element?(view, "#{flow}-edit-diverged-overwrite")

      view |> element("#{flow}-edit-diverged-overwrite") |> render_click()
      view |> element("#{flow}-edit-diverged-overwrite-confirm") |> render_click()
      settle(view)

      refute has_element?(view, "#{flow}-edit-diverged")
      assert stored(ctx.tenant, ctx.pipeline).name == "Renamed"
      assert has_element?(view, "#{flow}-layout-parallel[aria-checked='false']")
    end

    test "with unsaved changes, the user's own save on another page says You", ctx do
      %{wb: view, flow: flow} = ctx
      open_tab(ctx)
      view |> element(flow) |> render_hook("select_node", %{"path" => "pipeline"})
      rename(view, flow, "Renamed")

      save_elsewhere(ctx, "Saved in another tab", ctx.user)
      settle(view)

      assert has_element?(
               view,
               "#{flow}-edit-diverged",
               "You saved this pipeline on another page after you started editing"
             )
    end

    test "out of edit mode, with no draft, the flow reads the saved pipeline", ctx do
      %{wb: view, flow: flow} = ctx
      open_tab(ctx, "")
      view |> element(flow) |> render_hook("select_node", %{"path" => "pipeline"})
      refute render(view) =~ "Saved by an agent"

      save_elsewhere(ctx, "Saved by an agent")

      assert render(view) =~ "Saved by an agent"
    end
  end
end
