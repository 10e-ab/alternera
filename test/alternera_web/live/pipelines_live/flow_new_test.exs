defmodule AlterneraWeb.PipelinesLive.FlowNewTest do
  @moduledoc """
  A new pipeline made in the flow view (`FlowState.new_pipeline/4`): the
  page `/pipelines/new/flow` and the Workbench's `pipeline-flow:new` open a
  blank pipeline on a draft of its own, in edit mode; Create saves it and
  the flow becomes the created pipeline's. Every layout works on that one
  draft (`FlowParallel`), and Create from the editor's footer lands the same
  way, in the same layout. `?from_exchange=` (the page) and
  `pipeline-flow:new?from_exchange=` (the tab) seed it from a recorded
  exchange. Create under release control says the pipeline is not live yet.

  Each test's draft session is keyed by its own tenant, and it carries its
  opener's `$callers` (sandbox connection, gate override, settings-cache
  instance), so the application's supervisor and registry are shared
  without one test seeing another's.
  """

  use AlterneraWeb.ConnCase, async: true
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.TestHelpers
  import Alternera.ListFixtures, only: [create_http_exchange: 2]

  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Releases
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelinesLive.FlowEditing
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.PipelineFlowItem
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = MaskingFixtures.member(tenant, "tenant_admin")
    {:ok, conn: log_in_user(conn, admin), tenant: tenant, admin: admin}
  end

  # A new enabled pipeline is created with a response source.
  defp add_upstream(view, flow \\ "#pipeline-flow") do
    view
    |> element(flow)
    |> render_hook("flow_add_at", %{"list" => "implementation", "index" => "0"})

    view |> element("#{flow}-add-upstream") |> render_click()
  end

  defp set_meta(view, field, value) do
    view
    |> element("#pipeline-flow-pipeline-form")
    |> render_change(%{"_target" => ["pipeline", field], "pipeline" => %{field => value}})
  end

  test "opens a blank pipeline in edit mode, with Create", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")

    assert has_element?(view, ~s|h1|, "New pipeline")
    assert has_element?(view, "#pipeline-flow-actions #pipeline-flow-edit-save", "Create")
    refute has_element?(view, "#pipeline-flow-edit-discard")
    refute has_element?(view, "#pipeline-flow-edit-done")
    assert has_element?(view, "#pipeline-flow-mode-tests[disabled]")
    refute has_element?(view, "#pipeline-flow-open-editor")
    # A blank canvas: Implementation's + offers the response's source.
    refute has_element?(view, ~s|[data-flow-node="implementation/0"]|)
    render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "0"})
    assert has_element?(view, "#pipeline-flow-add-continue")
    assert has_element?(view, "#pipeline-flow-add-upstream")
  end

  test "the bar names what to fix, and a refused Create marks the name", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
    assert has_element?(view, ~s|[data-flow-node="match"]|, "no host yet")

    render_hook(view, "select_node", %{"path" => "pipeline"})
    render_click(view, "flow_set_host", %{"host_pattern" => "new.example.com"})
    add_upstream(view)
    render_hook(view, "select_node", %{"path" => "pipeline"})

    assert has_element?(view, "#pipeline-flow-edit-problems", "Name is required")
    refute has_element?(view, "#pipeline-flow-pipeline-form", "Name is required")

    view |> element("#pipeline-flow-edit-save") |> render_click()

    assert has_element?(view, "#pipeline-flow-edit-notice", "Not saved: Name is required")
    refute has_element?(view, "#pipeline-flow-edit-notice", "attribute")
    assert has_element?(view, "#pipeline-flow-pipeline-form", "Name is required")
  end

  test "Specific hosts puts back a host typed before Any host", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
    render_hook(view, "select_node", %{"path" => "match"})
    render_click(view, "flow_set_host", %{"host_pattern" => "typed.example.com"})

    view |> element("#pipeline-flow-match-host-any") |> render_click()
    view |> element("#pipeline-flow-match-host-specific") |> render_click()

    assert has_element?(view, "#pipeline-flow-match-host-input[value='typed.example.com']")
  end

  test "Create saves the pipeline and opens its flow",
       %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
    render_hook(view, "select_node", %{"path" => "pipeline"})

    set_meta(view, "name", "Made in the flow")

    render_hook(view, "flow_add_at", %{"list" => "before", "index" => "0"})
    view |> element("#pipeline-flow-add-rewrite") |> render_click()
    render_hook(view, "flow_add_at", %{"list" => "implementation", "index" => "0"})
    view |> element("#pipeline-flow-add-upstream") |> render_click()

    # A pipeline needs its host: the save check says so until it is set.
    view |> element("#pipeline-flow-edit-save") |> render_click()
    assert has_element?(view, "#pipeline-flow-edit-notice", "Host pattern is required")

    render_hook(view, "select_node", %{"path" => "match"})

    view
    |> element("#pipeline-flow-match-host")
    |> render_change(%{"host_pattern" => "made.example.com"})

    assert {:error, {:live_redirect, %{to: "/pipelines/" <> rest}}} =
             view |> element("#pipeline-flow-edit-save") |> render_click()

    [id, "flow"] = String.split(rest, "/")
    created = Ash.get!(Pipeline, id, tenant: tenant.id, authorize?: false)
    assert created.name == "Made in the flow"
    assert created.host_pattern == "made.example.com"
    assert [%{"plugin" => "rewrite"}] = created.before
    assert [%{"type" => "upstream", "id" => "upstream"}] = created.implementation
  end

  test "Create says a pipeline under release control is not live yet",
       %{conn: conn, tenant: tenant, admin: admin} do
    {:ok, _tenant} = Releases.turn_on(tenant, admin)

    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
    render_hook(view, "select_node", %{"path" => "pipeline"})

    view
    |> element("#pipeline-flow-pipeline-form")
    |> render_change(%{
      "_target" => ["pipeline", "name"],
      "pipeline" => %{"name" => "Not live yet"}
    })

    render_hook(view, "select_node", %{"path" => "match"})

    view
    |> element("#pipeline-flow-match-host")
    |> render_change(%{"host_pattern" => "not-live.example.com"})

    view
    |> element("#pipeline-flow")
    |> render_hook("flow_add_at", %{"list" => "implementation", "index" => "0"})

    view |> element("#pipeline-flow-add-upstream") |> render_click()
    view |> element("#pipeline-flow-edit-save") |> render_click()

    assert {_path, %{"info" => "Pipeline created. It is not live until it is released."}} =
             assert_redirect(view)
  end

  test "Create waits for a response source, or for the pipeline to be disabled",
       %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
    render_hook(view, "select_node", %{"path" => "pipeline"})
    set_meta(view, "name", "No source yet")
    render_hook(view, "select_node", %{"path" => "match"})

    view
    |> element("#pipeline-flow-match-host")
    |> render_change(%{"host_pattern" => "no-source.example.com"})

    assert has_element?(view, "#pipeline-flow-edit-problems", "Implementation is empty")

    view |> element("#pipeline-flow-edit-save") |> render_click()
    assert has_element?(view, "#pipeline-flow-edit-notice", "Implementation is empty")
    assert Ash.read!(Pipeline, tenant: tenant.id, authorize?: false) == []

    # Saved disabled, it may be built out before it runs.
    render_hook(view, "select_node", %{"path" => "pipeline"})
    set_meta(view, "enabled", "false")
    refute has_element?(view, "#pipeline-flow-edit-problems", "Implementation is empty")

    assert {:error, {:live_redirect, %{to: "/pipelines/" <> rest}}} =
             view |> element("#pipeline-flow-edit-save") |> render_click()

    [id, "flow"] = String.split(rest, "/")
    created = Ash.get!(Pipeline, id, tenant: tenant.id, authorize?: false)
    assert {created.enabled, created.implementation} == {false, []}
  end

  test "a path condition offers its path as the path label, as in the editor",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
    render_hook(view, "select_node", %{"path" => "match"})

    view
    |> element("#pipeline-flow-match-add-condition")
    |> render_change(%{"condition_type" => "path"})

    [%{"_eid" => eid}] = :sys.get_state(view.pid).socket.assigns.flow.draft.conditions

    render_hook(view, "update_condition", %{
      "key" => eid,
      "field" => "pattern",
      "value" => "/orders"
    })

    render_hook(view, "select_node", %{"path" => "pipeline"})
    suggestion = "#pipeline-flow-pipeline-path-label-suggestion"
    assert has_element?(view, suggestion, "path: /orders")

    view |> element("#{suggestion} button") |> render_click()

    assert has_element?(view, "#pipeline-flow-pipeline-label-path input[value='/orders']")
    refute has_element?(view, suggestion)
  end

  describe "the layouts share the draft" do
    # A change of layout leaves the session and joins it again. One that nobody
    # is in stops after `:editing_idle_ms` (100 ms in tests), and a new
    # pipeline's draft goes with it: on a busy machine the join came later.
    setup do
      Alternera.ScopedEnv.put_test_override(:editing_idle_ms, 60_000)
      :ok
    end

    defp name_in_editor(view, form \\ "#pipeline-editor-form"),
      do: view |> element("#{form} [name='pipeline[name]']") |> render()

    defp text_of(view) do
      view
      |> element("#pipeline-text-source")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
    end

    # The draft's text with `fields` over its lines, as the box sends it.
    defp edit_text(view, fields) do
      kept =
        view
        |> text_of()
        |> String.split("\n")
        |> Enum.reject(fn line ->
          Enum.any?(Map.keys(fields), &String.starts_with?(line, "#{&1}:"))
        end)

      lines = Enum.map(fields, fn {field, value} -> "#{field}: #{value}" end)
      text = Enum.join(lines ++ kept, "\n")
      view |> element("#pipeline-text") |> render_hook("pipeline_text_change", %{"text" => text})
    end

    test "offers all four, and what is typed on the canvas is in Parallel and Text", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
      assert has_element?(view, "#pipeline-flow-layout-parallel")
      assert has_element?(view, "#pipeline-flow-layout-text")

      render_hook(view, "select_node", %{"path" => "pipeline"})
      set_meta(view, "name", "Typed on the canvas")

      view |> element("#pipeline-flow-layout-parallel") |> render_click()
      assert has_element?(view, "#pipeline-flow[data-layout='parallel']")
      assert name_in_editor(view) =~ "Typed on the canvas"
      refute :sys.get_state(view.pid).socket.assigns.flow.editing?

      view |> element("#pipeline-flow-layout-text") |> render_click()
      assert text_of(view) =~ "Typed on the canvas"
    end

    test "what is edited in Parallel and Text is on the canvas", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_layout=parallel")
      assert has_element?(view, "#pipeline-flow-parallel #pipeline-editor-form")
      assert has_element?(view, "#pipeline-flow-parallel-save[disabled]", "Create")

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"name" => "Typed in the cards"}})
      |> render_change()

      assert has_element?(view, "#pipeline-flow-parallel-save:not([disabled])")

      view |> element("#pipeline-flow") |> render_hook("flow_layout", %{"layout" => "canvas"})
      assert has_element?(view, "#pipeline-flow[data-layout='canvas']")
      assert has_element?(view, ~s|[id$="-node-pipeline"]|, "Typed in the cards")
      flow = :sys.get_state(view.pid).socket.assigns.flow
      assert flow.editing?
      assert flow.draft.dirty?

      view |> element("#pipeline-flow-layout-text") |> render_click()
      edit_text(view, %{"name" => "Typed in the text", "host_pattern" => "text.example.com"})

      view |> element("#pipeline-flow") |> render_hook("flow_layout", %{"layout" => "canvas"})
      assert has_element?(view, ~s|[id$="-node-pipeline"]|, "Typed in the text")
    end

    test "a step added in the draft and gone into in the editor is selected on the canvas",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_layout=text")
      edit_text(view, %{"before" => "[{id: added, plugin: rewrite, settings: {}}]"})
      view |> element("#pipeline-flow-layout-parallel") |> render_click()

      view
      |> element("#pipeline-editor-form")
      |> render_hook("editing_focus", %{"node" => "added", "field" => nil})

      view |> element("#pipeline-flow") |> render_hook("flow_layout", %{"layout" => "canvas"})

      flow = :sys.get_state(view.pid).socket.assigns.flow
      assert flow.selected.path == "before/0"
      assert flow.editing?
    end

    test "a step only a saved pipeline's draft has is selected on the canvas",
         %{conn: conn, tenant: tenant} do
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Saved",
            host_pattern: "draft-step.example.com",
            priority: 100,
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=text")
      edit_text(view, %{"before" => "[{id: added, plugin: rewrite, settings: {}}]"})
      view |> element("#pipeline-flow-layout-parallel") |> render_click()

      view
      |> element("#pipeline-editor-form")
      |> render_hook("editing_focus", %{"node" => "added", "field" => nil})

      view |> element("#pipeline-flow") |> render_hook("flow_layout", %{"layout" => "canvas"})

      assert :sys.get_state(view.pid).socket.assigns.flow.selected.path == "before/0"
    end

    test "Create in Parallel lands on the created pipeline, in Parallel",
         %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_layout=parallel")

      params = %{"pipeline" => %{"name" => "Made in Parallel", "host_pattern" => "p.example.com"}}
      view |> form("#pipeline-editor-form", params) |> render_change()

      view
      |> element("#pipeline-add-step-implementation")
      |> render_change(%{
        "_target" => ["add_step", "implementation"],
        "add_step" => %{"implementation" => "upstream"}
      })

      view |> form("#pipeline-editor-form", params) |> render_submit()

      {path, _flash} = assert_redirect(view)

      assert %URI{path: "/pipelines/" <> rest, query: "pipeline_layout=parallel"} =
               URI.parse(path)

      [id, "flow"] = String.split(rest, "/")
      created = Ash.get!(Pipeline, id, tenant: tenant.id, authorize?: false)
      assert created.name == "Made in Parallel"

      {:ok, view, _html} = live(conn, path)
      assert has_element?(view, "#pipeline-flow[data-layout='parallel']")
      assert name_in_editor(view) =~ "Made in Parallel"
    end

    test "Create in Text lands on the created pipeline, in Text", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_layout=text")
      assert has_element?(view, "#pipeline-flow-parallel-save", "Create")

      edit_text(view, %{
        "name" => "Made in Text",
        "host_pattern" => "t.example.com",
        "implementation" => "[{type: upstream}]"
      })

      view |> form("#pipeline-editor-form") |> render_submit()

      {path, _flash} = assert_redirect(view)
      assert path =~ ~r{^/pipelines/[0-9a-f-]+/flow\?pipeline_layout=text$}
    end

    # A link that names its tenant (a Workbench or a notification under
    # another tenant than the session's) keeps naming it: the created
    # pipeline's flow would otherwise be looked up in the session's tenant.
    test "Create keeps the tenant the link named", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} =
        live(conn, ~p"/pipelines/new/flow?#{[pipeline_layout: "text", tenant_id: tenant.id]}")

      edit_text(view, %{
        "name" => "Made for a named tenant",
        "host_pattern" => "n.example.com",
        "implementation" => "[{type: upstream}]"
      })

      view |> form("#pipeline-editor-form") |> render_submit()

      {path, _flash} = assert_redirect(view)
      %URI{query: query} = URI.parse(path)

      assert URI.decode_query(query) == %{
               "pipeline_layout" => "text",
               "tenant_id" => tenant.id
             }
    end

    test "a refused Create stays on the draft and says why", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_layout=parallel")

      params = %{"pipeline" => %{"priority" => "70"}}
      view |> form("#pipeline-editor-form", params) |> render_change()
      view |> form("#pipeline-editor-form", params) |> render_submit()

      assert has_element?(view, "#pipeline-flow[data-layout='parallel']")
      assert has_element?(view, "#pipeline-flow-parallel-save")
    end

    test "the editor's Discard draft ends the new pipeline: back to the list", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_layout=parallel")

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"name" => "Thrown away"}})
      |> render_change()

      view |> element("#editing-discard") |> render_click()
      view |> element("#editing-discard-confirm") |> render_click()

      assert_redirect(view, ~p"/pipelines")
    end

    test "the tabs of a pipeline not created stay off in Parallel", %{conn: conn} do
      {:ok, view, _html} =
        live(conn, ~p"/pipelines/new/flow?pipeline_layout=parallel&pipeline_tab=history")

      assert has_element?(view, "#pipeline-flow-mode-tests[disabled]")
      assert has_element?(view, "#pipeline-flow-mode-executions[disabled]")
      assert has_element?(view, "#pipeline-flow-parallel #pipeline-editor-form")
      refute has_element?(view, "#pipeline-editor-form [name='pipeline[name]'][readonly]")
    end

    test "a Call step in the draft draws its callee: nothing reads the draft's id",
         %{conn: conn, tenant: tenant} do
      callee =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Callee",
            host_pattern: "callee.example.com",
            priority: 100,
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_layout=text")

      edit_text(view, %{
        "name" => "Calls",
        "host_pattern" => "c.example.com",
        "before" => "[{id: call-it, plugin: call, settings: {pipeline_id: #{callee.id}}}]"
      })

      view |> element("#pipeline-flow") |> render_hook("flow_layout", %{"layout" => "canvas"})
      assert has_element?(view, ~s|[data-flow-node="before/0"]|, "Callee")
    end

    test "a Call step in the draft offers the tenant's pipelines", %{conn: conn, tenant: tenant} do
      callee =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Callee",
            host_pattern: "callee.example.com",
            priority: 100,
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow?pipeline_layout=text")

      edit_text(view, %{
        "name" => "Calls",
        "host_pattern" => "c.example.com",
        "before" => "[{id: call-it, plugin: call, settings: {}}]"
      })

      view |> element("#pipeline-flow") |> render_hook("flow_layout", %{"layout" => "canvas"})
      render_hook(view, "select_node", %{"path" => "before/0"})

      assert has_element?(view, ~s|select[name$="-pipeline"] option[value="#{callee.id}"]|)
    end

    test "an earlier revision is still refused", %{conn: conn, tenant: tenant} do
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Revised",
            host_pattern: "revised.example.com",
            priority: 100,
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      pipeline
      |> Ash.Changeset.for_update(:update, %{priority: 60})
      |> Ash.update!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?revision=1&pipeline_layout=parallel")

      assert has_element?(view, "#pipeline-flow[data-layout='canvas']")
      refute has_element?(view, "#pipeline-flow-layout-parallel")
      refute has_element?(view, "#pipeline-flow-layout-text")
    end
  end

  test "a member who may not write pipelines cannot open one", %{conn: conn, tenant: tenant} do
    viewer = MaskingFixtures.member(tenant, "log_viewer")

    assert {:error, {:live_redirect, %{to: "/pipelines", flash: flash}}} =
             live(log_in_user(conn, viewer), ~p"/pipelines/new/flow")

    assert flash["error"] =~ "may not create pipelines"

    # Refused by the render before the socket connects too, which builds
    # no flow and opens no draft.
    refused = get(log_in_user(conn, viewer), ~p"/pipelines/new/flow")

    assert redirected_to(refused) == "/pipelines"

    assert Phoenix.Flash.get(refused.assigns.flash, :error) ==
             "You may not create pipelines in this tenant."
  end

  test "before the socket connects: the heading and a loading line", %{conn: conn} do
    document =
      conn |> get(~p"/pipelines/new/flow") |> html_response(200) |> LazyHTML.from_document()

    assert document |> LazyHTML.query("title") |> LazyHTML.text() =~ "Flow: New pipeline"
    assert document |> LazyHTML.query("h1") |> LazyHTML.text() =~ "New pipeline"
    assert document |> LazyHTML.query("#pipeline-flow-loading") |> Enum.count() == 1
  end

  describe "as a Workbench tab" do
    test "opens on a draft of its own and is re-keyed once created",
         %{tenant: tenant, admin: admin} do
      assert PipelineFlowItem.valid_id?("new")
      {:ok, state} = PipelineFlowItem.load("new", %{current_user: admin, tenant_id: tenant.id})

      key = PipelineFlowItem.key(state)
      assert "pipeline-flow:new:" <> uuid = key
      assert PipelineFlowItem.valid_id?("new:" <> uuid)
      assert PipelineFlowItem.title(state) == "Flow · New pipeline"
      assert state.editing?

      # A reload opens the same draft.
      {:ok, again} =
        PipelineFlowItem.load("new:" <> uuid, %{current_user: admin, tenant_id: tenant.id})

      assert PipelineFlowItem.key(again) == key

      saved =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Saved",
            host_pattern: "saved.example.com",
            priority: 100,
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, created} = FlowState.read(saved.id, admin, tenant.id)

      assert {:ok, ^created, [{:rekey, "pipeline-flow:" <> id}]} =
               PipelineFlowItem.handle_info({:flow_created, created}, %{state: state}, %{})

      assert id == saved.id
    end

    test "a reload opens the draft as typed, in the layout asked for",
         %{tenant: tenant, admin: admin} do
      {:ok, state} = PipelineFlowItem.load("new", %{current_user: admin, tenant_id: tenant.id})
      op = %{"type" => "set_meta", "field" => "name", "value" => "Before the reload"}
      state = FlowEditing.apply_ops(state, [op], admin)
      "pipeline-flow:" <> id = PipelineFlowItem.key(state)

      # A reload comes back within the session's idle time, ten minutes in
      # production but 100 ms in tests (`:editing_idle_ms`), after which a
      # never-saved pipeline's draft goes with the session. A loaded machine
      # can take longer than that between the leave and the load: hold the
      # session a minute for the reload, then give it its own time back.
      session = Sessions.lookup(FlowState.draft_key(state))
      idle_ms = :sys.get_state(session).idle_ms
      :sys.replace_state(session, &%{&1 | idle_ms: :timer.minutes(1)})
      FlowEditing.leave(state)

      ctx = %{current_user: admin, tenant_id: tenant.id}
      assert {:ok, again} = PipelineFlowItem.load(id, ctx)
      assert again.drawn_from.name == "Before the reload"
      :sys.replace_state(session, &%{&1 | idle_ms: idle_ms})
      FlowEditing.leave(again)

      item = Map.put(ctx, :page_url, "/pipelines?pipeline_layout=text")
      assert {:ok, %{layout: :text} = text} = PipelineFlowItem.load(id, item)
      assert PipelineFlowItem.key(text) == "pipeline-flow:" <> id
    end

    test "opened again it is the tab already open", %{tenant: tenant, admin: admin} do
      {:ok, state} = PipelineFlowItem.load("new", %{current_user: admin, tenant_id: tenant.id})
      key = PipelineFlowItem.key(state)

      other = %{key: "pipeline:x", tenant_id: tenant.id}
      tab = %{key: key, tenant_id: tenant.id}

      assert PipelineFlowItem.open_key("new", [other, tab], tenant.id) == key
      assert PipelineFlowItem.open_key("new", [other], tenant.id) == nil
    end

    test "only a tab of the same tenant answers", %{tenant: tenant, admin: admin} do
      {:ok, state} = PipelineFlowItem.load("new", %{current_user: admin, tenant_id: tenant.id})
      tab = %{key: PipelineFlowItem.key(state), tenant_id: tenant.id}

      assert PipelineFlowItem.open_key("new", [tab], create_tenant().id) == nil
    end

    test "a new tab of another tenant stays, and the tenant asked in gets its own",
         %{conn: conn, tenant: tenant, admin: admin} do
      other = create_tenant()
      create_membership(admin, other, "tenant_admin")
      {view, key, _flow} = new_tab(conn)

      # The page's tenant moved without the tabs closing (`switch_tenant/2`
      # closes them, so this is the guard behind that).
      :sys.replace_state(view.pid, fn state ->
        put_in(state.socket.assigns.page_tenant_id, other.id)
      end)

      render_hook(view, "open", %{"item" => "pipeline-flow:new"})

      tabs = :sys.get_state(view.pid).socket.assigns.tabs.tabs
      assert %{tenant_id: tenant_id} = Enum.find(tabs, &(&1.key == key))
      assert tenant_id == tenant.id
      assert [%{tenant_id: opened}] = Enum.reject(tabs, &(&1.key == key))
      assert opened == other.id
    end

    defp new_tab(conn, url \\ "http://localhost/pipelines") do
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => url, "stored" => nil})
      render_hook(view, "open", %{"item" => "pipeline-flow:new"})

      key = render(view) |> then(&Regex.run(~r/data-workbench-item="([^"]+)"/, &1)) |> Enum.at(1)
      assert "pipeline-flow:new:" <> _uuid = key
      {view, key, "#" <> Workbench.item_dom_id(key) <> "-flow"}
    end

    test "Create in Parallel re-keys the tab to the created pipeline, in Parallel",
         %{conn: conn, tenant: tenant} do
      {view, key, flow} = new_tab(conn)

      view |> element("#{flow}-layout-parallel") |> render_click()
      form = "#{flow}-parallel #p0-pipeline-editor-form"

      params = %{"pipeline" => %{"name" => "Tab made", "host_pattern" => "tab.example.com"}}
      view |> form(form, params) |> render_change()

      view
      |> element("#{flow}-parallel [id$='pipeline-add-step-implementation']")
      |> render_change(%{
        "_target" => ["add_step", "implementation"],
        "add_step" => %{"implementation" => "upstream"}
      })

      assert has_element?(view, "#{flow}-parallel-save", "Create")

      view |> form(form, params) |> render_submit()
      render(view)
      render(view)

      [created] = Ash.read!(Pipeline, tenant: tenant.id, authorize?: false)
      assert created.name == "Tab made"

      refute has_element?(view, ~s|[data-workbench-item="#{key}"]|)
      new_flow = "#" <> Workbench.item_dom_id("pipeline-flow:#{created.id}") <> "-flow"
      assert has_element?(view, "#{new_flow}[data-layout='parallel']")
      assert has_element?(view, "#{new_flow}-parallel #p0-pipeline-editor-form")
      assert has_element?(view, "#{new_flow}-parallel-save", "Save")
    end

    test "Create on the canvas leaves the created pipeline's tab in edit mode",
         %{conn: conn, tenant: tenant} do
      {view, _key, flow} = new_tab(conn)

      view |> element(flow) |> render_hook("select_node", %{"path" => "pipeline"})

      view
      |> element("#{flow}-pipeline-form")
      |> render_change(%{
        "_target" => ["pipeline", "name"],
        "pipeline" => %{"name" => "On the tab"}
      })

      view |> element(flow) |> render_hook("select_node", %{"path" => "match"})

      view
      |> element("#{flow}-match-host")
      |> render_change(%{"host_pattern" => "tab.example.com"})

      add_upstream(view, flow)
      view |> element("#{flow}-edit-save") |> render_click()
      render(view)
      render(view)

      [created] = Ash.read!(Pipeline, tenant: tenant.id, authorize?: false)
      tabs = :sys.get_state(view.pid).socket.assigns.tabs.tabs

      assert %{state: %{editing?: true}} =
               Enum.find(tabs, &(&1.key == "pipeline-flow:#{created.id}"))
    end

    test "the editor's Discard draft closes the tab", %{conn: conn} do
      {view, _key, flow} = new_tab(conn, "http://localhost/pipelines?pipeline_layout=parallel")

      form = "#{flow}-parallel #p0-pipeline-editor-form"
      view |> form(form, %{"pipeline" => %{"name" => "Thrown away"}}) |> render_change()

      view |> element("#p0-editing-discard") |> render_click()
      view |> element("#p0-editing-discard-confirm") |> render_click()
      render(view)

      refute has_element?(view, flow)
    end

    test "what the tab's editor typed is on its canvas, and closing asks first",
         %{conn: conn} do
      {view, key, flow} = new_tab(conn, "http://localhost/pipelines?pipeline_layout=parallel")
      assert has_element?(view, "#{flow}[data-layout='parallel']")

      form = "#{flow}-parallel #p0-pipeline-editor-form"
      view |> form(form, %{"pipeline" => %{"name" => "In the tab"}}) |> render_change()

      render_hook(view, "close", %{"key" => key})
      assert has_element?(view, "#{flow}-close-warning")
      refute has_element?(view, "#{flow}-close-save")
      view |> element("#{flow}-close-stay") |> render_click()

      view |> element(flow) |> render_hook("flow_layout", %{"layout" => "canvas"})
      assert has_element?(view, ~s|#{flow} [id$="-node-pipeline"]|, "In the tab")

      render_hook(view, "close", %{"key" => key})
      view |> element("#{flow}-close-discard") |> render_click()
      render(view)
      refute has_element?(view, flow)
    end
  end

  describe "seeded from a recorded exchange" do
    defp seed_exchange(tenant) do
      create_http_exchange(tenant, %{url: "https://seeded.example.test/orders/7"})
    end

    test "the page opens the draft on the seed", %{conn: conn, tenant: tenant} do
      exchange = seed_exchange(tenant)
      path = FlowComponents.new_flow_path(%{"from_exchange" => exchange.id})
      assert path == "/pipelines/new/flow?from_exchange=#{exchange.id}"

      {:ok, view, _html} = live(conn, path <> "&pipeline_layout=parallel")

      assert has_element?(view, "#pipeline_host_pattern[value='seeded.example.test']")
      refute has_element?(view, "#pipeline-flow-seed-notice")
    end

    # What the seed filled in is the draft's change: Create is offered
    # without an edit, where a blank pipeline has nothing to create yet.
    test "the seeded draft is unsaved, so Create is offered at once",
         %{conn: conn, tenant: tenant} do
      exchange = seed_exchange(tenant)
      path = FlowComponents.new_flow_path(%{"from_exchange" => exchange.id})

      {:ok, view, _html} = live(conn, path)

      assert has_element?(view, "#pipeline-flow-edit-save:not([disabled])", "Create")
      assert has_element?(view, "#pipeline-flow-edit-changes", "unsaved changes in the draft")

      {:ok, view, _html} = live(conn, path <> "&pipeline_layout=parallel")
      assert has_element?(view, "#pipeline-flow-parallel-save:not([disabled])", "Create")

      {:ok, blank, _html} = live(conn, FlowComponents.new_flow_path(%{}))
      assert has_element?(blank, "#pipeline-flow-edit-save[disabled]", "Create")
    end

    # The page opens the draft's session and joins it a moment later. A
    # session no participant is in stops after `:editing_idle_ms` and drops a new
    # document's draft, and the join opens it again with
    # `FlowState.draft_open_opts/1`: as the page first opened it, seed and
    # blank base, or the seeded fields would stop being unsaved. Opened here
    # on a key of its own, so no timing decides whether the reopen happens
    # (a 1 ms idle stop let a loaded runner's session stop before each of
    # the join's five tries).
    test "a seeded draft opened again after an idle stop is still unsaved",
         %{conn: conn, tenant: tenant} do
      exchange = seed_exchange(tenant)
      path = FlowComponents.new_flow_path(%{"from_exchange" => exchange.id})

      {:ok, view, _html} = live(conn, path)
      flow = :sys.get_state(view.pid).socket.assigns.flow

      key = Sessions.new_key(tenant.id, :pipeline)
      {:ok, pid} = Sessions.open(key, FlowState.draft_open_opts(flow))
      assert :sys.get_state(pid).dirty

      # What the reopen used to be given: nothing to measure against.
      blank_key = Sessions.new_key(tenant.id, :pipeline)
      {:ok, blank} = Sessions.open(blank_key, seed: %{})
      refute :sys.get_state(blank).dirty
    end

    # The seed connects the exchange, so the draft previews on it before
    # Create, as a saved pipeline previews on its connected exchange.
    test "the seeded draft previews on its exchange before Create",
         %{conn: conn, tenant: tenant} do
      exchange = seed_exchange(tenant)
      # The test env logs at `level: :none`. The draft's `new:…` id is no
      # pipeline's: nothing is read by it, so nothing fails.
      raise_module_level(Alternera.Pipelines.ApiActions, :error)

      {view, log} =
        with_log(fn ->
          {:ok, view, _html} =
            live(conn, FlowComponents.new_flow_path(%{"from_exchange" => exchange.id}))

          # The preview runs in the background: its reads are logged, if at
          # all, by the time it ends (on a loaded machine, a while later).
          render_async(view, 10_000)
          view
        end)

      refute log =~ "failed to read"

      assert has_element?(
               view,
               "[id$='pipeline-preview-option-source'][data-exchange-id='#{exchange.id}']"
             )

      {:ok, blank, _html} = live(conn, FlowComponents.new_flow_path(%{}))
      refute has_element?(blank, "[id$='pipeline-preview-selector']")
    end

    test "a seed the exchange cannot give opens a blank pipeline and says why",
         %{conn: conn} do
      path = FlowComponents.new_flow_path(%{"from_exchange" => Ecto.UUID.generate()})
      # The test env logs at `level: :none`.
      raise_module_level(AlterneraWeb.Live.Shared.PipelineEditorHost, :error)

      {view, log} =
        with_log(fn ->
          {:ok, view, _html} = live(conn, path)
          view
        end)

      assert log =~ "Failed to load exchange"
      assert has_element?(view, "#pipeline-flow-seed-notice", "Request not found.")
      assert has_element?(view, ~s|h1|, "New pipeline")
    end

    test "the tab opens on the seed, and the same seed again is that tab",
         %{tenant: tenant, admin: admin} do
      exchange = seed_exchange(tenant)
      key = FlowComponents.new_workbench_key(%{"from_exchange" => exchange.id})
      assert key == "pipeline-flow:new?from_exchange=#{exchange.id}"
      "pipeline-flow:" <> id = key
      assert PipelineFlowItem.valid_id?(id)

      ctx = %{current_user: admin, tenant_id: tenant.id}
      {:ok, state} = PipelineFlowItem.load(id, ctx)
      on_exit(fn -> FlowEditing.leave(state) end)

      assert state.drawn_from.host_pattern == "seeded.example.test"
      assert state.seed == %{"from_exchange" => exchange.id}
      assert state.seed_notice == nil

      tab = %{key: PipelineFlowItem.key(state), tenant_id: tenant.id, state: state}
      blank = %{key: "pipeline-flow:new:other", tenant_id: tenant.id, state: %{seed: %{}}}

      assert PipelineFlowItem.open_key(id, [blank, tab], tenant.id) == tab.key
      assert PipelineFlowItem.open_key("new", [blank, tab], tenant.id) == blank.key
    end
  end
end
