defmodule AlterneraWeb.PipelinesLive.FlowEditingTest do
  @moduledoc """
  The flow view as an editor (`PipelinesLive.FlowEditing`,
  `FlowEvents`, `FlowPipelinePanel`): the Pipeline settings, Edit, the
  draft's changes, Save, Discard and Done; and the quiet session client
  it writes with (`Editing.Session.join/3`'s `quiet:`).

  Each test's editing session is keyed by its own pipeline, and it carries
  its opener's `$callers` (sandbox connection, gate override, settings-cache
  instance), so the application's supervisor and registry are shared
  without one test seeing another's.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-edit-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Flow edit #{System.unique_integer([:positive])}",
          host_pattern: "flow-edit-#{tenant.id}.example.com",
          priority: 50,
          labels: %{"team" => "core"},
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant, pipeline: pipeline, key: key}
  end

  defp stored(tenant, pipeline),
    do: Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false)

  defp draft_document(key),
    do: key |> Sessions.lookup() |> Session.snapshot() |> Map.fetch!(:document)

  defp open(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    view
  end

  defp edit(view) do
    render_hook(view, "select_node", %{"path" => "pipeline"})
    view
  end

  defp set_name(view, name) do
    view
    |> element("#pipeline-flow-pipeline-form")
    |> render_change(%{"_target" => ["pipeline", "name"], "pipeline" => %{"name" => name}})
  end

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
      client = Session.client_of(pid, ctx.user, 1_000)
      {:ok, _} = Session.resolve_divergence(pid, client, :take_theirs)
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

  describe "the Pipeline and Match boxes" do
    test "the canvas draws the pipeline's settings and its match", %{
      conn: conn,
      pipeline: pipeline
    } do
      view = open(conn, pipeline)

      assert has_element?(view, ~s|[data-flow-node="pipeline"]|, pipeline.name)
      assert has_element?(view, ~s|[data-flow-node="pipeline"]|, "team=core")
      assert has_element?(view, ~s|[data-flow-node="match"]|, "flow-edit-")
      assert has_element?(view, ~s|[data-flow-node="match"]|, "every request")

      render_hook(view, "select_node", %{"path" => "match"})
      assert has_element?(view, "#pipeline-flow-match-conditions", "None")
    end

    test "in edit mode the match's conditions and host change in the draft",
         %{conn: conn, pipeline: pipeline, tenant: tenant, key: key} do
      view = open(conn, pipeline)
      render_hook(view, "select_node", %{"path" => "match"})

      view
      |> element("#pipeline-flow-match-add-condition")
      |> render_change(%{"condition_type" => "method"})

      [%{"type" => "method", "value" => "GET", "_eid" => eid}] = draft_document(key)["conditions"]
      assert has_element?(view, ~s|[data-flow-node="match"]|, "method GET")

      view
      |> element(~s|#pipeline-flow-match-condition-#{eid} [phx-value-value="POST"]|)
      |> render_click()

      assert [%{"value" => "POST"}] = draft_document(key)["conditions"]

      view
      |> element("#pipeline-flow-match-host")
      |> render_change(%{"host_pattern" => " api.example.test "})

      assert draft_document(key)["host_pattern"] == "api.example.test"

      # The Private switch (`Pipelines.Private`) flips the draft's field and
      # leaves the host.
      view |> element("#pipeline-flow-match-private") |> render_click()
      assert draft_document(key)["private"] == true
      assert draft_document(key)["labels"]["path"] == "[private]"
      assert draft_document(key)["host_pattern"] == "api.example.test"
      assert has_element?(view, "#pipeline-flow-match-host-private")
      # Drawn as a call from then on (`FlowState.private?/1`).
      assert has_element?(view, ~s|[data-flow-node="match"]|, "Parameters")
      assert has_element?(view, "#pipeline-flow[data-private='true']")

      view |> element("#pipeline-flow-match-private") |> render_click()
      assert draft_document(key)["private"] == false
      # Switching back leaves the label: it is the user's now.
      assert draft_document(key)["labels"]["path"] == "[private]"

      view
      |> element(~s|#pipeline-flow-match-condition-#{eid} [phx-click="remove_condition"]|)
      |> render_click()

      assert draft_document(key)["conditions"] == []
      assert stored(tenant, pipeline).conditions == []
    end

    test "the host is Any host or Specific hosts, as in the editor",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = open(conn, pipeline)
      render_hook(view, "select_node", %{"path" => "match"})
      assert has_element?(view, "#pipeline-flow-match-conditions")
      assert has_element?(view, "#pipeline-flow-match-host-specific[aria-checked='true']")
      assert has_element?(view, "#pipeline-flow-match-host-input")

      view |> element("#pipeline-flow-match-host-any") |> render_click()
      assert draft_document(key)["host_pattern"] == "*"
      assert has_element?(view, "#pipeline-flow-match-host-any[aria-checked='true']")
      assert has_element?(view, "#pipeline-flow-match-host-any-note", "performance")
      refute has_element?(view, "#pipeline-flow-match-host-input")
      # The canvas says it in words, never the `*`.
      assert has_element?(view, ~s|[data-flow-node="match"]|, "any host")

      # Specific hosts puts the saved host back.
      view |> element("#pipeline-flow-match-host-specific") |> render_click()
      assert draft_document(key)["host_pattern"] == pipeline.host_pattern

      assert has_element?(
               view,
               "#pipeline-flow-match-host-input[value='#{pipeline.host_pattern}']"
             )
    end

    test "a draft put back as it was saved has nothing to save or discard",
         %{conn: conn, pipeline: pipeline} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "match"})

      view |> element("#pipeline-flow-match-host-any") |> render_click()
      assert has_element?(view, "#pipeline-flow-edit-changes", "1 unsaved change")
      refute has_element?(view, "#pipeline-flow-edit-save[disabled]")

      view |> element("#pipeline-flow-match-host-specific") |> render_click()
      assert has_element?(view, "#pipeline-flow-edit-changes", "No unsaved changes")
      assert has_element?(view, "#pipeline-flow-edit-save[disabled]")
      assert has_element?(view, "#pipeline-flow-edit-discard[disabled]")
    end

    test "Specific hosts puts back a host typed since the draft began",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "match"})
      render_click(view, "flow_set_host", %{"host_pattern" => "typed.example.com"})

      view |> element("#pipeline-flow-match-host-any") |> render_click()
      view |> element("#pipeline-flow-match-host-specific") |> render_click()

      assert draft_document(key)["host_pattern"] == "typed.example.com"
    end

    test "Discard forgets a typed host, so Specific hosts does not bring it back",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "match"})
      view |> element("#pipeline-flow-match-host-any") |> render_click()
      view |> element("#pipeline-flow-edit-save") |> render_click()

      view |> element("#pipeline-flow-match-host-specific") |> render_click()
      render_click(view, "flow_set_host", %{"host_pattern" => "typed.example.com"})
      view |> element("#pipeline-flow-match-host-any") |> render_click()
      view |> edit() |> set_name("Thrown away")
      view |> element("#pipeline-flow-edit-discard") |> render_click()

      render_hook(view, "select_node", %{"path" => "match"})
      view |> element("#pipeline-flow-match-host-specific") |> render_click()
      refute draft_document(key)["host_pattern"] == "typed.example.com"
    end

    test "Save and Discard stand in the bottom bar, off until something changed",
         %{conn: conn, pipeline: pipeline} do
      view = conn |> open(pipeline) |> edit()
      assert has_element?(view, "#pipeline-flow-edit-save[disabled]")
      assert has_element?(view, "#pipeline-flow-edit-discard[disabled]")

      set_name(view, "Changed")
      refute has_element?(view, "#pipeline-flow-edit-save[disabled]")
      refute has_element?(view, "#pipeline-flow-edit-discard[disabled]")

      assert has_element?(view, "#pipeline-flow-actions #pipeline-flow-edit-save")
      assert has_element?(view, "#pipeline-flow-actions #pipeline-flow-edit-discard")
      refute has_element?(view, "#pipeline-flow-edit-bar button")
    end
  end

  describe "a container's own settings" do
    setup %{tenant: tenant, pipeline: pipeline} do
      pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            before: [
              %{
                "id" => "pick",
                "type" => "choice",
                "branches" => [
                  %{"when" => [%{"type" => "method", "value" => "GET"}], "steps" => []}
                ]
              },
              %{
                "id" => "guard",
                "type" => "try",
                "steps" => [],
                "catches" => [%{"steps" => [], "then" => "continue"}]
              },
              %{
                "id" => "kept",
                "type" => "around",
                "plugin" => "response_cache",
                "settings" => %{},
                "steps" => [
                  %{"id" => "inner", "plugin" => "rewrite", "settings" => %{"rewrites" => []}}
                ]
              }
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.update!()

      {:ok, pipeline: pipeline}
    end

    defp doc_node(key, id),
      do: Enum.find(draft_document(key)["before"], &(&1["id"] == id))

    test "a choice: branches, their fields and conditions, and Otherwise",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/0"})
      dom = "#pipeline-flow-container"

      view |> element("#{dom}-add-branch") |> render_click()
      assert [_, second] = doc_node(key, "pick")["branches"]
      eid = second["_eid"]

      view
      |> element("form[id^='pipeline-flow-container-branch-1-fields-']")
      |> render_change(%{
        "_target" => ["description"],
        "path" => "before/0",
        "part" => eid,
        "description" => "Posts"
      })

      # The picker sends itself alone, as a browser does: its owner names
      # the choice's path and the branch.
      owner = "part|before/0|#{eid}"

      view
      |> element("#{dom}-branch-1-add-condition")
      |> render_change(%{
        "_target" => ["node_condition_type", owner],
        "node_condition_type" => %{owner => "method"}
      })

      branch = Enum.at(doc_node(key, "pick")["branches"], 1)
      assert branch["description"] == "Posts"
      assert [%{"type" => "method"}] = branch["when"]

      view |> element("#{dom}-otherwise") |> render_click()
      assert doc_node(key, "pick")["otherwise"] == []
      assert has_element?(view, "#{dom}-otherwise", "Remove Otherwise")

      view |> element("#{dom}-branch-1-remove") |> render_click()
      assert [_only] = doc_node(key, "pick")["branches"]
      assert has_element?(view, "#{dom}-branch-0-remove[disabled]")
    end

    test "a try: catches, their errors and Then",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/1"})
      dom = "#pipeline-flow-container"

      [first] = doc_node(key, "guard")["catches"]

      view
      |> element("form[id^='pipeline-flow-container-catch-0-fields-']")
      |> render_change(%{
        "_target" => ["errors"],
        "path" => "before/1",
        "part" => first["_eid"],
        "errors" => "timeout, not_found"
      })

      view
      |> element("form[id^='pipeline-flow-container-catch-0-fields-']")
      |> render_change(%{
        "_target" => ["then"],
        "path" => "before/1",
        "part" => first["_eid"],
        "then" => "propagate"
      })

      assert [%{"errors" => ["timeout", "not_found"], "then" => "propagate"}] =
               doc_node(key, "guard")["catches"]

      view |> element("#{dom}-add-catch") |> render_click()
      assert [_, _] = doc_node(key, "guard")["catches"]
    end

    test "a cache: its settings, limits and condition lists",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/2"})
      form = "form[id^='pipeline-flow-container-cache-fields-']"

      view
      |> element(form)
      |> render_change(%{"_target" => ["ttl"], "path" => "before/2", "ttl" => "60"})

      view
      |> element(form)
      |> render_change(%{
        "_target" => ["max_entries"],
        "path" => "before/2",
        "max_entries" => "10"
      })

      owner = "cache|before/2|skip_lookup_when"

      view
      |> element("#pipeline-flow-container-skip-lookup-add-condition")
      |> render_change(%{
        "_target" => ["node_condition_type", owner],
        "node_condition_type" => %{owner => "method"}
      })

      cache = doc_node(key, "kept")["settings"]
      assert cache["ttl"] == 60
      assert cache["limits"] == %{"max_entries" => 10}
      assert [%{"type" => "method"}] = cache["skip_lookup_when"]

      render_click(view, "remove_condition", %{"key" => owner <> "|0"})
      refute Map.has_key?(doc_node(key, "kept")["settings"], "skip_lookup_when")
    end
  end

  describe "the declared parameters and context" do
    test "are the editor's panels in edit mode, each change into the draft",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = open(conn, pipeline)
      render_hook(view, "select_node", %{"path" => "pipeline"})
      assert has_element?(view, "#pipeline-flow-pipeline-declarations", "Parameters")

      edit(view)
      render_hook(view, "select_node", %{"path" => "pipeline"})

      view |> element("#pipeline-flow-pipeline-parameters-add") |> render_click()

      view
      |> element("#pipeline-flow-pipeline-parameter-0-name")
      |> render_change(%{"parameters" => %{"0" => %{"name" => "region"}}})

      view
      |> element("#pipeline-flow-pipeline-parameter-0-required")
      |> render_change(%{"parameters" => %{"0" => %{"required" => "true"}}})

      assert [%{"name" => "region", "required" => true, "kind" => "input"}] =
               draft_document(key)["parameters"]

      view |> element("#pipeline-flow-pipeline-context-add") |> render_click()

      view
      |> element("#pipeline-flow-pipeline-context-0-name")
      |> render_change(%{"context" => %{"0" => %{"name" => "tenant_code"}}})

      assert [%{"name" => "tenant_code", "type" => "text"}] = draft_document(key)["context"]

      view |> element("#pipeline-flow-pipeline-parameter-0-remove") |> render_click()
      assert draft_document(key)["parameters"] == []
    end

    test "the match is edited in the Match box, which the settings link to",
         %{conn: conn, pipeline: pipeline} do
      view = open(conn, pipeline)
      render_hook(view, "select_node", %{"path" => "pipeline"})
      view |> element("#pipeline-flow-pipeline-open-match") |> render_click()
      assert has_element?(view, "#pipeline-flow-details", "Match")
      refute has_element?(view, "#pipeline-flow-pipeline-open-editor")
    end
  end

  describe "adding, moving and removing steps" do
    setup %{tenant: tenant, pipeline: pipeline} do
      pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            before: [
              %{"id" => "rw", "plugin" => "rewrite", "settings" => %{"rewrites" => []}},
              %{"id" => "tf", "plugin" => "transform", "settings" => %{"actions" => []}}
            ],
            after: [
              %{
                "id" => "pick",
                "type" => "choice",
                "branches" => [
                  %{"when" => [%{"type" => "method", "value" => "GET"}], "steps" => []}
                ]
              }
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.update!()

      {:ok, pipeline: pipeline}
    end

    defp ids(nodes), do: Enum.map(nodes, & &1["id"])

    test "a Set step added on the canvas is stored with go on, others fail",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()

      render_hook(view, "flow_add_at", %{"list" => "before", "index" => "2"})
      render_hook(view, "flow_add", %{"picked" => "set"})
      render_hook(view, "flow_add_at", %{"list" => "before", "index" => "3"})
      render_hook(view, "flow_add", %{"picked" => "transform"})

      assert [_rw, _tf, set, transform] = draft_document(key)["before"]
      assert set["on_error"] == "continue"
      refute Map.has_key?(transform, "on_error")

      render_hook(view, "select_node", %{"path" => "before/2"})
      assert has_element?(view, "[id$='-node-on-error'] option[value='continue'][selected]")
    end

    test "a step's error policy and timeout are fields in edit mode",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/0"})
      form = "form[id^='pipeline-flow-node-policy-']"

      view
      |> element(form)
      |> render_change(%{
        "_target" => ["on_error"],
        "path" => "before/0",
        "on_error" => "continue"
      })

      view
      |> element(form)
      |> render_change(%{
        "_target" => ["timeout_ms"],
        "path" => "before/0",
        "timeout_ms" => "2500"
      })

      assert [%{"id" => "rw", "on_error" => "continue", "timeout_ms" => 2500} | _] =
               draft_document(key)["before"]

      # Not a number: refused, and said why.
      view
      |> element(form)
      |> render_change(%{
        "_target" => ["timeout_ms"],
        "path" => "before/0",
        "timeout_ms" => "soon"
      })

      # The field keeps what was typed, marked, with why under it.
      assert has_element?(
               view,
               "[id^='pipeline-flow-node-timeout'].alternera-input-error[value='soon']"
             )

      assert has_element?(view, "#pipeline-flow-details", "whole number")
      refute has_element?(view, "#pipeline-flow-edit-notice")

      # Empty: the default again.
      view
      |> element(form)
      |> render_change(%{"_target" => ["timeout_ms"], "path" => "before/0", "timeout_ms" => ""})

      refute Map.has_key?(hd(draft_document(key)["before"]), "timeout_ms")
    end

    test "a step's id and description are fields in edit mode, each change into the draft",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = open(conn, pipeline)
      edit(view)
      render_hook(view, "select_node", %{"path" => "before/0"})

      view
      |> element("form[id^='pipeline-flow-node-fields-']")
      |> render_change(%{
        "_target" => ["description"],
        "path" => "before/0",
        "step_id" => "rw",
        "description" => "Rewrites the head"
      })

      assert [%{"id" => "rw", "description" => "Rewrites the head"} | _] =
               draft_document(key)["before"]

      view
      |> element("form[id^='pipeline-flow-node-fields-']")
      |> render_change(%{
        "_target" => ["step_id"],
        "path" => "before/0",
        "step_id" => "rewrite-head",
        "description" => "Rewrites the head"
      })

      assert [%{"id" => "rewrite-head"} | _] = draft_document(key)["before"]
      assert has_element?(view, "#pipeline-flow-details", "rewrite-head")

      form_id =
        view
        |> element("form[id^='pipeline-flow-node-fields-']")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("id")
        |> hd()

      # An id another step has: refused, and said why.
      view
      |> element("form[id^='pipeline-flow-node-fields-']")
      |> render_change(%{
        "_target" => ["step_id"],
        "path" => "before/0",
        "step_id" => "tf",
        "description" => "Rewrites the head"
      })

      assert [%{"id" => "rewrite-head"} | _] = draft_document(key)["before"]

      # The refused id stays in its field, marked, with why under it; the
      # form is not drawn anew under the user's typing.
      assert has_element?(view, "form[id='#{form_id}']")

      assert has_element?(
               view,
               "[id^='pipeline-flow-node-step-id'].alternera-input-error[value='tf']"
             )

      assert has_element?(view, "#pipeline-flow-details", "already used")
      refute has_element?(view, "#pipeline-flow-edit-notice")

      # Another field's change leaves the refused id as it is.
      view
      |> element("form[id^='pipeline-flow-node-fields-']")
      |> render_change(%{
        "_target" => ["description"],
        "path" => "before/0",
        "step_id" => "tf",
        "description" => "Rewrites it"
      })

      assert has_element?(
               view,
               "[id^='pipeline-flow-node-step-id'].alternera-input-error[value='tf']"
             )

      # Save waits while the field shows what the draft refused: it would
      # save the old id, not the one shown.
      view |> element("#pipeline-flow-edit-save") |> render_click()
      assert has_element?(view, "#pipeline-flow-edit-notice", ~s(the id "tf" was refused))
      assert [%{"id" => "rewrite-head"} | _] = draft_document(key)["before"]
      assert has_element?(view, "#pipeline-flow-edit-save")

      # An id the draft takes clears the mark.
      view
      |> element("form[id^='pipeline-flow-node-fields-']")
      |> render_change(%{
        "_target" => ["step_id"],
        "path" => "before/0",
        "step_id" => "head",
        "description" => "Rewrites it"
      })

      assert [%{"id" => "head"} | _] = draft_document(key)["before"]
      refute has_element?(view, "[id^='pipeline-flow-node-step-id'].alternera-input-error")
      assert has_element?(view, "[id^='pipeline-flow-node-step-id'][value='head']")
    end

    test "the id and timeout fields send as typed, not on leaving the field",
         %{conn: conn, pipeline: pipeline} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/0"})

      for field <- ["step-id", "timeout"] do
        assert has_element?(view, "[id^='pipeline-flow-node-#{field}'][phx-debounce='300']")
      end
    end

    # Enter in a field: the fields send their own changes, so the submit
    # LiveView takes in the browser's place changes nothing (no inline
    # handler: the CSP refuses them).
    test "Enter in the step's forms submits nothing", %{conn: conn, pipeline: pipeline, key: key} do
      view = open(conn, pipeline)
      edit(view)
      render_hook(view, "select_node", %{"path" => "before/0"})
      before = draft_document(key)

      view |> element("form[id^='pipeline-flow-node-fields-']") |> render_submit()
      view |> element("form[id^='pipeline-flow-node-policy-']") |> render_submit()
      view |> element("#pipeline-flow-step-editor-form") |> render_submit()

      assert draft_document(key) == before
      refute has_element?(view, "#pipeline-flow-edit-notice")
    end

    test "a step's Enabled switch changes it in edit mode only",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = open(conn, pipeline)
      edit(view)
      render_hook(view, "select_node", %{"path" => "before/0"})
      view |> element("#pipeline-flow-details-enabled") |> render_click()

      assert [%{"id" => "rw", "enabled" => false} | _] = draft_document(key)["before"]
      assert has_element?(view, "#pipeline-flow-details-enabled[aria-checked='false']")
      assert has_element?(view, ~s|[data-flow-node="before/0"]|, "disabled")

      view |> element("#pipeline-flow-details-enabled") |> render_click()
      assert [%{"id" => "rw"} = rw | _] = draft_document(key)["before"]
      assert rw["enabled"] in [true, nil]

      # The step the response comes from has none.
      render_hook(view, "select_node", %{"path" => "implementation/0"})
      refute has_element?(view, "#pipeline-flow-details-enabled")
    end

    test "places show in edit mode only, and none beside the response's source",
         %{conn: conn, pipeline: pipeline} do
      view = open(conn, pipeline)

      assert has_element?(view, ~s|[data-flow-slot][data-list="before"][data-index="2"]|)
      assert has_element?(view, ~s|[data-flow-slot][data-list="after/0/branch:0"]|)
      refute has_element?(view, ~s|[data-flow-slot][data-list="implementation"]|)
      assert has_element?(view, ~s|[data-flow-node="before/0"][data-flow-draggable]|)
      refute has_element?(view, ~s|[data-flow-node="implementation/0"][data-flow-draggable]|)
    end

    # The command palette and a screen reader have only a place's name: it
    # says where the step goes, by the steps around it or by its list.
    test "each place and step is named for the command palette", %{conn: conn, pipeline: pipeline} do
      view = conn |> open(pipeline) |> edit()

      assert has_element?(view, "[data-palette-section='Steps'] #pipeline-flow-slot-before-0")
      assert has_element?(view, "#pipeline-flow-slot-before-0[aria-label='Add a step before rw']")

      assert has_element?(
               view,
               "#pipeline-flow-slot-before-1[aria-label='Add a step between rw and tf']"
             )

      assert has_element?(view, "#pipeline-flow-slot-before-2[aria-label='Add a step after tf']")

      assert has_element?(
               view,
               ~s|[data-flow-slot][data-list="after/0/branch:0"][aria-label^="Add a step to pick, "]|
             )

      assert has_element?(view, ~s|[data-flow-node="before/0"][data-palette-label$=" rw"]|)
      assert has_element?(view, ~s|[data-flow-node="before/0"][data-palette-label^="Step: "]|)
    end

    test "a Try added is one the pipeline saves: its catch says what happens then",
         %{conn: conn, pipeline: pipeline, tenant: tenant} do
      view = conn |> open(pipeline) |> edit()

      view |> element("#pipeline-flow-slot-before-0") |> render_click()
      view |> element("#pipeline-flow-add-container-try") |> render_click()
      view |> element("#pipeline-flow-edit-save") |> render_click()

      refute has_element?(view, "#pipeline-flow-edit-notice", "then")

      assert [%{"type" => "try", "catches" => [%{"then" => "continue"}]} | _] =
               stored(tenant, pipeline).before
    end

    test "a + opens the picker; a pick adds the step there and opens it",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()

      view |> element("#pipeline-flow-slot-before-1") |> render_click()
      assert has_element?(view, "#pipeline-flow-add-plugins")
      refute has_element?(view, "#pipeline-flow-add-upstream")

      view |> element("#pipeline-flow-add-store") |> render_click()

      [rw, added, tf] = draft_document(key)["before"]
      assert {rw["id"], tf["id"]} == {"rw", "tf"}
      assert added["plugin"] == "store"
      assert added["settings"]["operation"] == "get"
      assert has_element?(view, "#pipeline-flow-details", added["id"])
    end

    test "the picker's filter narrows the plugins", %{conn: conn, pipeline: pipeline} do
      view = conn |> open(pipeline) |> edit()
      view |> element("#pipeline-flow-slot-before-0") |> render_click()

      view |> element("#pipeline-flow-add-filter") |> render_change(%{"filter" => "rewrite"})

      assert has_element?(view, "#pipeline-flow-add-rewrite")
      refute has_element?(view, "#pipeline-flow-add-store")
    end

    test "a step and a container go into a choice's branch",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()

      view |> element(~s|[data-list="after/0/branch:0"][data-index="0"]|) |> render_click()
      view |> element("#pipeline-flow-add-transform") |> render_click()
      view |> element(~s|[data-list="after/0/branch:0"][data-index="1"]|) |> render_click()
      view |> element("#pipeline-flow-add-container-try") |> render_click()

      [%{"branches" => [%{"steps" => [transform, try]}]}] = draft_document(key)["after"]
      assert transform["plugin"] == "transform"
      assert try["type"] == "try"
    end

    test "a step dropped on a place moves there", %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()

      render_hook(view, "flow_move", %{"path" => "before/0", "list" => "before", "index" => 2})
      assert ids(draft_document(key)["before"]) == ["tf", "rw"]

      render_hook(view, "flow_move", %{
        "path" => "before/1",
        "list" => "after/0/branch:0",
        "index" => 0
      })

      assert ids(draft_document(key)["before"]) == ["tf"]
      [%{"branches" => [%{"steps" => moved}]}] = draft_document(key)["after"]
      assert ids(moved) == ["rw"]
    end

    test "Move earlier and Move later move a step one place", %{
      conn: conn,
      pipeline: pipeline,
      key: key
    } do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/0"})

      assert has_element?(view, "#pipeline-flow-details-move-earlier[disabled]")
      view |> element("#pipeline-flow-details-move-later") |> render_click()
      assert ids(draft_document(key)["before"]) == ["tf", "rw"]

      # The moved step stays open, now at its new place.
      assert has_element?(view, "#pipeline-flow-details-move-later[disabled]")
      view |> element("#pipeline-flow-details-move-earlier") |> render_click()
      assert ids(draft_document(key)["before"]) == ["rw", "tf"]
    end

    test "Remove takes the step out of the draft", %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/1"})

      view |> element("#pipeline-flow-details-remove") |> render_click()

      assert ids(draft_document(key)["before"]) == ["rw"]
      refute has_element?(view, "#pipeline-flow-details")
    end

    test "the response's source stays put", %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()

      render_hook(view, "flow_move", %{
        "path" => "implementation/0",
        "list" => "before",
        "index" => 0
      })

      assert ids(draft_document(key)["before"]) == ["rw", "tf"]
      assert has_element?(view, "#pipeline-flow-edit-notice", "stays where it is")

      render_hook(view, "select_node", %{"path" => "implementation/0"})
      refute has_element?(view, "#pipeline-flow-details-move-earlier")
      refute has_element?(view, "#pipeline-flow-details-move-later")
    end

    test "Remove takes the response's source out; Implementation's + adds Continue instead",
         %{conn: conn, pipeline: pipeline, key: key, tenant: tenant} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "implementation/0"})

      view |> element("#pipeline-flow-details-remove") |> render_click()

      assert draft_document(key)["implementation"] == []
      assert has_element?(view, ~s|[data-flow-slot][data-list="implementation"]|)

      render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "0"})
      assert has_element?(view, "#pipeline-flow-add-pivots")
      assert has_element?(view, "#pipeline-flow-add-plugins")

      view |> element("#pipeline-flow-add-continue") |> render_click()

      assert [%{"type" => "continue", "id" => "continue"}] =
               draft_document(key)["implementation"]

      view |> element("#pipeline-flow-edit-save") |> render_click()
      assert [%{"type" => "continue"}] = stored(tenant, pipeline).implementation
    end

    test "with the response's source removed, own steps make the response",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "flow_remove", %{"path" => "implementation/0"})

      render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "0"})
      view |> element("#pipeline-flow-add-store") |> render_click()

      assert [%{"plugin" => "store"}] = draft_document(key)["implementation"]

      # Beside own steps no pivot is offered.
      render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "1"})
      refute has_element?(view, "#pipeline-flow-add-pivots")
      refute has_element?(view, "#pipeline-flow-add-continue")
    end

    defp set_implementation(pipeline, tenant, implementation, attrs \\ %{}) do
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        Map.put(attrs, :implementation, implementation),
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()
    end

    defp cached_upstream do
      %{
        "id" => "cache-1",
        "type" => "around",
        "plugin" => "response_cache",
        "settings" => %{},
        "steps" => [%{"id" => "upstream", "type" => "upstream"}]
      }
    end

    test "Remove on an Upstream in a response cache takes the cache along",
         %{conn: conn, pipeline: pipeline, key: key, tenant: tenant} do
      set_implementation(pipeline, tenant, [cached_upstream()])

      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "implementation/0/cache/0"})

      assert view
             |> element("#pipeline-flow-details-remove")
             |> render()
             |> String.contains?("response cache around it")

      view |> element("#pipeline-flow-details-remove") |> render_click()

      assert draft_document(key)["implementation"] == []

      render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "0"})
      assert has_element?(view, "#pipeline-flow-add-continue")
      assert has_element?(view, "#pipeline-flow-add-upstream")
    end

    test "an empty response cache offers Upstream, not Continue",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "flow_remove", %{"path" => "implementation/0"})
      render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "0"})
      view |> element("#pipeline-flow-add-container-cache") |> render_click()

      assert [%{"plugin" => "response_cache", "steps" => []}] =
               draft_document(key)["implementation"]

      render_hook(view, "flow_add_at", %{"list" => "implementation/0/cache", "index" => "0"})
      assert has_element?(view, "#pipeline-flow-add-upstream")
      refute has_element?(view, "#pipeline-flow-add-continue")

      render_hook(view, "flow_add", %{"picked" => "continue"})
      assert [%{"steps" => []}] = draft_document(key)["implementation"]

      render_hook(view, "flow_add", %{"picked" => "upstream"})

      assert [%{"steps" => [%{"type" => "upstream", "id" => "upstream"}]}] =
               draft_document(key)["implementation"]
    end

    test "a pivot removed from its Try is added back inside the Try, by its kind's id",
         %{conn: conn, pipeline: pipeline, key: key, tenant: tenant} do
      set_implementation(pipeline, tenant, [
        %{
          "id" => "guard",
          "type" => "try",
          "steps" => [%{"id" => "upstream", "type" => "upstream"}],
          "catches" => [%{"errors" => [], "when" => [], "steps" => [], "then" => "propagate"}]
        }
      ])

      view = conn |> open(pipeline) |> edit()
      render_hook(view, "flow_remove", %{"path" => "implementation/0/try/0"})
      assert [%{"id" => "guard", "steps" => []}] = draft_document(key)["implementation"]

      render_hook(view, "flow_add_at", %{"list" => "implementation/0/try", "index" => "0"})
      assert has_element?(view, "#pipeline-flow-add-continue")
      view |> element("#pipeline-flow-add-continue") |> render_click()

      assert [%{"id" => "guard", "steps" => [%{"type" => "continue", "id" => "continue"}]}] =
               draft_document(key)["implementation"]
    end

    test "Upstream is not offered while the host reaches only an answer-only site",
         %{conn: conn, pipeline: pipeline, key: key, tenant: tenant} do
      Alternera.ReverseProxyTestHelpers.set_tenant_reverse_proxy!(tenant, true)

      Alternera.ReverseProxyTestHelpers.create_reverse_site!(tenant,
        hostname: pipeline.host_pattern,
        answer_only: true
      )

      view = conn |> open(pipeline) |> edit()
      render_hook(view, "flow_remove", %{"path" => "implementation/0"})

      render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "0"})
      assert has_element?(view, "#pipeline-flow-add-continue")
      refute has_element?(view, "#pipeline-flow-add-upstream")

      render_hook(view, "flow_add", %{"picked" => "upstream"})
      assert draft_document(key)["implementation"] == []
    end

    test "nothing is added beside the response's source", %{
      conn: conn,
      pipeline: pipeline,
      key: key
    } do
      view = conn |> open(pipeline) |> edit()

      render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "1"})

      assert has_element?(view, "#pipeline-flow-edit-notice", "Nothing goes beside")
      assert ids(draft_document(key)["implementation"]) == ["upstream"]
    end
  end

  describe "renaming an output" do
    # A Script step that declares `total`, a later step reading it as a
    # location and a template, a branch condition and a script reading it.
    defp declared_pipeline(pipeline, tenant) do
      calc = %{
        "id" => "calc",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => "outputs.total = 1\nreturn nil",
          "outputs" => [%{"name" => "total", "type" => "number", "description" => ""}],
          "targets" => [
            %{"output" => "outputs", "key" => "total", "to" => %{"in" => "vars", "name" => "t"}}
          ]
        }
      }

      reader = %{
        "id" => "reader",
        "plugin" => "transform",
        "settings" => %{
          "source" => %{"in" => "steps", "id" => "calc", "output" => "outputs", "key" => "total"},
          "target" => %{"in" => "vars", "name" => "seen"},
          "actions" => []
        }
      }

      lua = %{
        "id" => "lua",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => "return tostring(steps.calc.outputs.total)"
        }
      }

      branch = %{
        "when" => [
          %{
            "type" => "step",
            "id" => "calc",
            "output" => "outputs",
            "key" => "total",
            "operator" => "equals",
            "value" => "${steps.calc.outputs.total}"
          }
        ],
        "steps" => []
      }

      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{
          before: [
            calc,
            reader,
            lua,
            %{"id" => "pick", "type" => "choice", "branches" => [branch]}
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()
    end

    defp script_field(view, suffix) do
      [id] =
        view
        |> element("#pipeline-flow-step-editor #{suffix}")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("id")

      id
    end

    test "in the list takes the readers, the script and its To row along",
         %{conn: conn, tenant: tenant, pipeline: pipeline, key: key} do
      declared_pipeline(pipeline, tenant)
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/0"})

      name = script_field(view, "[id$='-declared-0-name']")
      view |> element("##{name}") |> render_change(%{"_target" => [name], name => "sum"})

      # The step editor's change reaches the flow after the event returns.
      render(view)
      assert [calc, reader, lua, pick] = draft_document(key)["before"]
      assert calc["settings"]["source"] == "outputs.sum = 1\nreturn nil"
      assert [%{"name" => "sum"}] = calc["settings"]["outputs"]
      assert [%{"key" => "sum"}] = calc["settings"]["targets"]
      assert reader["settings"]["source"]["key"] == "sum"
      assert lua["settings"]["source"] == "return tostring(steps.calc.outputs.sum)"

      assert [%{"key" => "sum", "value" => "${steps.calc.outputs.sum}"}] =
               pick["branches"] |> hd() |> Map.fetch!("when")
    end

    test "typed in the script alone moves nothing; the offer then renames",
         %{conn: conn, tenant: tenant, pipeline: pipeline, key: key} do
      declared_pipeline(pipeline, tenant)
      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/0"})

      source = script_field(view, "textarea[id$='-source']")

      view
      |> element("##{source}")
      |> render_change(%{"_target" => [source], source => "outputs.sum = 1\nreturn nil"})

      render(view)

      assert [calc, reader | _rest] = draft_document(key)["before"]
      assert [%{"name" => "total"}] = calc["settings"]["outputs"]
      assert reader["settings"]["source"]["key"] == "total"

      view
      |> element("#pipeline-flow-step-editor [id$='-declared-rename-button']")
      |> render_click()

      render(view)

      assert [calc, reader, lua | _rest] = draft_document(key)["before"]
      assert [%{"name" => "sum"}] = calc["settings"]["outputs"]
      assert calc["settings"]["source"] == "outputs.sum = 1\nreturn nil"
      assert [%{"key" => "sum"}] = calc["settings"]["targets"]
      assert reader["settings"]["source"]["key"] == "sum"
      assert lua["settings"]["source"] == "return tostring(steps.calc.outputs.sum)"
    end
  end

  describe "renaming a step" do
    test "takes a later step's From, a step condition and a template along",
         %{conn: conn, tenant: tenant, pipeline: pipeline, key: key} do
      calc = %{
        "id" => "calc",
        "plugin" => "transform",
        "settings" => %{"target" => %{"in" => "vars", "name" => "calc"}, "actions" => []}
      }

      reader = %{
        "id" => "reader",
        "plugin" => "transform",
        "settings" => %{
          "source" => %{"in" => "steps", "id" => "calc", "output" => "body"},
          "target" => %{"in" => "vars", "name" => "seen"},
          "actions" => []
        }
      }

      branch = %{
        "when" => [
          %{
            "type" => "step",
            "id" => "calc",
            "output" => "body",
            "operator" => "equals",
            "value" => "${steps.calc.body}"
          }
        ],
        "steps" => []
      }

      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{before: [calc, reader, %{"id" => "pick", "type" => "choice", "branches" => [branch]}]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()

      view = conn |> open(pipeline) |> edit()
      render_hook(view, "select_node", %{"path" => "before/0"})

      render_hook(view, "flow_set_node", %{
        "_target" => ["step_id"],
        "path" => "before/0",
        "step_id" => "price"
      })

      assert [%{"id" => "price"}, read, pick] = draft_document(key)["before"]
      assert read["settings"]["source"]["id"] == "price"

      assert [%{"id" => "price", "value" => "${steps.price.body}"}] =
               pick["branches"] |> hd() |> Map.fetch!("when")
    end

    test "a save takes the pipeline's tests along", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      calc = %{
        "id" => "calc",
        "plugin" => "transform",
        "settings" => %{"target" => %{"in" => "vars", "name" => "calc"}, "actions" => []}
      }

      pipeline
      |> Ash.Changeset.for_update(:update, %{before: [calc]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()

      check = %{
        "type" => "step_called",
        "operator" => "exactly",
        "value" => 1,
        "pipeline_id" => to_string(pipeline.id),
        "step_id" => "calc"
      }

      test =
        Alternera.Testing.PipelineTest
        |> Ash.Changeset.for_create(:create, %{
          pipeline_id: pipeline.id,
          name: "calc is called",
          input: %{
            "method" => "GET",
            "url" => "http://x.example/",
            "headers" => %{},
            "body" => ""
          },
          expectations: %{"combinator" => "and", "assertions" => [check], "groups" => []},
          stubs: [
            %{
              kind: :call,
              pipeline_id: pipeline.id,
              step_id: "calc",
              ordinal: 0,
              method: "GET",
              url: "http://token.example/",
              status_code: 200
            }
          ]
        })
        |> Ash.create!(tenant: tenant.id, authorize?: false)

      view = conn |> open(pipeline) |> edit()

      render_hook(view, "flow_set_node", %{
        "_target" => ["step_id"],
        "path" => "before/0",
        "step_id" => "price"
      })

      view |> element("#pipeline-flow-edit-save") |> render_click()
      assert [%{"id" => "price"}] = stored(tenant, pipeline).before

      test =
        Alternera.Testing.PipelineTest
        |> Ash.get!(test.id, tenant: tenant.id, authorize?: false)
        |> Ash.load!(:stubs, tenant: tenant.id, authorize?: false)

      assert [%{step_id: "price"}] = test.stubs
      assert [%{"step_id" => "price"}] = test.expectations["assertions"]
    end
  end

  describe "a refused save" do
    test "marks the step it names, and its details say where",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      calc = %{
        "id" => "calc",
        "plugin" => "transform",
        "settings" => %{"target" => %{"in" => "vars", "name" => "calc"}, "actions" => []}
      }

      reader = %{
        "id" => "reader",
        "plugin" => "transform",
        "settings" => %{
          "source" => %{"in" => "steps", "id" => "calc", "output" => "body"},
          "target" => %{"in" => "vars", "name" => "seen"},
          "actions" => []
        }
      }

      pipeline
      |> Ash.Changeset.for_update(:update, %{before: [calc, reader]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()

      view = conn |> open(pipeline) |> edit()
      render_hook(view, "flow_remove", %{"path" => "before/0"})

      card = ~s|[data-flow-node="before/0"]|
      # Not before a save was tried, as the name's errors.
      refute has_element?(view, card <> ".alternera-flow-node-unsaveable")

      view |> element("#pipeline-flow-edit-save") |> render_click()

      assert has_element?(view, "#pipeline-flow-edit-notice", "Not saved")
      assert has_element?(view, card <> ".alternera-flow-node-unsaveable", "Fix to save")

      render_hook(view, "select_node", %{"path" => "before/0"})

      assert has_element?(
               view,
               ~s|#pipeline-flow-step-editor[data-save-errors]|,
               "step calc, which is not a step of this pipeline"
             )

      # A Discard takes the mark away with the draft's changes.
      view |> element("#pipeline-flow-edit-discard") |> render_click()
      refute has_element?(view, ".alternera-flow-node-unsaveable")
    end
  end

  test "a choice's Step Output condition offers the steps before it, as the pipeline editor does",
       %{conn: conn, pipeline: pipeline, tenant: tenant} do
    first = %{"id" => "first", "plugin" => "transform", "settings" => %{"actions" => []}}

    choice = %{
      "id" => "pick",
      "type" => "choice",
      "branches" => [
        %{
          "when" => [
            %{"type" => "step", "id" => "first", "output" => "body", "operator" => "exists"}
          ],
          "steps" => []
        }
      ]
    }

    pipeline
    |> Ash.Changeset.for_update(:update, %{before: [first, choice]},
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.update!()

    view = conn |> open(pipeline) |> edit()
    render_hook(view, "select_node", %{"path" => "before/1"})
    html = view |> element("#pipeline-flow-container-branch-0") |> render()

    assert has_element?(
             view,
             "#pipeline-flow-container-branch-0 select option[value='first'][selected]"
           )

    assert has_element?(
             view,
             "#pipeline-flow-container-branch-0 select option[value='body'][selected]"
           )

    refute html =~ "not a step before this one"
    refute html =~ "not an output of this step"
    refute html =~ "No step before this one leaves an output to read."
  end

  describe "moving a choice's branches" do
    setup %{tenant: tenant, pipeline: pipeline} do
      branch = fn method ->
        %{
          "description" => method,
          "when" => [%{"type" => "method", "value" => method}],
          "steps" => []
        }
      end

      pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            after: [
              %{
                "id" => "pick",
                "type" => "choice",
                "branches" => Enum.map(~w(GET POST PUT), branch)
              },
              %{"id" => "one", "type" => "choice", "branches" => [branch.("GET")]}
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.update!()

      {:ok, pipeline: pipeline}
    end

    defp methods(key),
      do: Enum.map(hd(draft_document(key)["after"])["branches"], & &1["description"])

    test "arrows show in edit mode only, and only where there is more than one branch",
         %{conn: conn, pipeline: pipeline} do
      view = open(conn, pipeline)

      assert has_element?(view, "[id='pipeline-flow-branch-after/0-0-earlier'][disabled]")
      assert has_element?(view, "[id='pipeline-flow-branch-after/0-2-later'][disabled]")

      assert has_element?(
               view,
               ~s|[data-flow-branch-of="after/0"][data-branch="1"] [data-flow-branch-handle]|
             )

      refute has_element?(view, ~s|[data-flow-branch-of="after/1"]|)
    end

    test "an arrow moves a branch one place", %{
      conn: conn,
      pipeline: pipeline,
      tenant: tenant,
      key: key
    } do
      view = open(conn, pipeline)

      view |> element("[id='pipeline-flow-branch-after/0-0-later']") |> render_click()
      assert methods(key) == ~w(POST GET PUT)

      view |> element("[id='pipeline-flow-branch-after/0-2-earlier']") |> render_click()
      assert methods(key) == ~w(POST PUT GET)

      # The pipeline itself is unchanged until Save.
      assert ~w(GET POST PUT) ==
               Enum.map(hd(stored(tenant, pipeline).after)["branches"], & &1["description"])
    end

    test "a branch dragged onto another takes its place", %{
      conn: conn,
      pipeline: pipeline,
      key: key
    } do
      view = open(conn, pipeline)

      render_hook(view, "flow_move_branch", %{"path" => "after/0", "from" => 2, "to" => 0})
      assert methods(key) == ~w(PUT GET POST)

      # Not a choice of this pipeline: nothing moves, and it says so.
      render_hook(view, "flow_move_branch", %{"path" => "before/9", "from" => 0, "to" => 1})
      assert methods(key) == ~w(PUT GET POST)
      assert has_element?(view, "#pipeline-flow-edit-notice", "no longer in the flow")
    end
  end

  describe "the linked exchange" do
    setup %{tenant: tenant, pipeline: pipeline} do
      exchange =
        Alternera.ListFixtures.create_http_exchange(tenant, %{
          url: "https://flow-edit.example.com/parts/1",
          applied_pipeline_ids: [pipeline.id]
        })

      {:ok, exchange: exchange}
    end

    defp settings(view) do
      render_hook(view, "select_node", %{"path" => "pipeline"})
      view
    end

    test "is shown, and changed only in edit mode", %{conn: conn, pipeline: pipeline} do
      view = conn |> open(pipeline) |> settings()

      assert has_element?(view, "#pipeline-flow-linked-exchange-form")
    end

    test "a pasted id links the exchange in the draft, and Clear unlinks it",
         %{conn: conn, pipeline: pipeline, tenant: tenant, exchange: exchange, key: key} do
      view = conn |> open(pipeline) |> edit()

      view
      |> element("#pipeline-flow-linked-exchange-form")
      |> render_submit(%{"exchange_id" => " #{exchange.id} "})

      assert draft_document(key)["source_exchange_id"] == exchange.id
      assert has_element?(view, "#pipeline-flow-linked-exchange-id", exchange.id)
      assert has_element?(view, "#pipeline-flow-pipeline-linked", String.slice(exchange.id, 0, 8))
      assert stored(tenant, pipeline).source_exchange_id == nil

      view |> element("#pipeline-flow-linked-exchange-clear") |> render_click()
      assert draft_document(key)["source_exchange_id"] == nil
      assert has_element?(view, "#pipeline-flow-linked-exchange-none")
    end

    test "an id that is no exchange of the tenant is refused, saying why",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = conn |> open(pipeline) |> edit()

      view
      |> element("#pipeline-flow-linked-exchange-form")
      |> render_submit(%{"exchange_id" => "nope"})

      assert has_element?(view, "#pipeline-flow-edit-notice", "not an exchange id")

      missing = Ecto.UUID.generate()

      view
      |> element("#pipeline-flow-linked-exchange-form")
      |> render_submit(%{"exchange_id" => missing})

      assert has_element?(view, "#pipeline-flow-edit-notice", "No exchange with id #{missing}")

      assert draft_document(key)["source_exchange_id"] == nil
    end

    test "Connect it links the exchange the flow was opened with",
         %{conn: conn, pipeline: pipeline, exchange: exchange, key: key} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")
      edit(view)

      view |> element("#pipeline-flow-link-opened-exchange") |> render_click()

      assert draft_document(key)["source_exchange_id"] == exchange.id
      refute has_element?(view, "#pipeline-flow-link-opened-exchange")
    end

    test "outside edit mode a writer connects the opened exchange, written at once",
         %{conn: conn, pipeline: pipeline, tenant: tenant, exchange: exchange} do
      {:ok, view, _html} =
        live(
          conn,
          ~p"/pipelines/#{pipeline}/flow?pipeline_tab=executions&exchange=#{exchange.id}"
        )

      view = settings(view)
      refute has_element?(view, "#pipeline-flow-linked-exchange-form")

      view |> element("#pipeline-flow-link-opened-exchange") |> render_click()

      assert stored(tenant, pipeline).source_exchange_id == exchange.id
      refute has_element?(view, "#pipeline-flow-link-opened-exchange")
    end
  end

  describe "a quiet client" do
    test "is told nothing; an observer is", %{user: user, pipeline: pipeline, key: key} do
      {:ok, pid} = Sessions.open(key, seed: %{})
      {:ok, quiet, _snapshot} = Session.join(pid, user, mode: :edit, quiet: true)
      Session.observe(pid)

      other = spawn_link(fn -> Process.sleep(:infinity) end)
      {:ok, loud, _snapshot} = Session.join(pid, user, mode: :edit, pid: other)

      {:ok, _rev} =
        Session.apply(pid, loud, %{"type" => "set_meta", "field" => "name", "value" => "Loud"})

      assert_receive {:editing_observed, ^key}
      refute_receive {:editing, ^key, _message}, 100

      # It still writes.
      {:ok, _rev} =
        Session.apply(pid, quiet, %{
          "type" => "set_meta",
          "field" => "name",
          "value" => pipeline.name
        })

      assert draft_document(key)["name"] == pipeline.name
    end
  end
end
