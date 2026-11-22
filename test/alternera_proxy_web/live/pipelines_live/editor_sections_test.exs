defmodule AlterneraProxyWeb.PipelinesLive.EditorSectionsTest do
  @moduledoc """
  The pipeline editor's sections, Before, Implementation and After, and On
  error: each lists its nodes with a picker (steps and containers) in its
  header, except Implementation while it holds its pivot (Continue or
  Upstream), a step card of its own; an empty Implementation's picker
  offers the pivots first, and a Try that is its only node offers them in
  its empty steps. A node
  moves up and down within its list and, through the `SortableNodes` hook's
  `drop_node`, into another list (never into an Implementation holding the
  pivot); DOM ids follow the node's path; Transform and Script editors have
  no "Runs on" field; a save refusal is shown at the node it names, by step
  id; and save writes the sections, On error and the deadline.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  require Ash.Query

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Settings.Defaults

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Sections Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "sections_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  @upstream %{"id" => "upstream", "type" => "upstream"}

  # A pipeline given no sections gets Implementation `[Upstream]`.
  defp create_pipeline(tenant, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Sections #{System.unique_integer([:positive])}",
          host_pattern: "sections.example.com",
          priority: 50,
          implementation: [@upstream]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  defp step_ids(nodes), do: Enum.map(nodes, & &1["id"])

  # `list` is the picker's list key: `before`, `implementation` (while it
  # holds no pivot), `after` or `on_error`.
  defp add_step(view, plugin, list) do
    view
    |> element("#pipeline-add-step-#{String.replace(list, "/", "-")}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => plugin}})
  end

  # The pick of `plugin` for `list`, sent through the picker `picker`.
  defp add_step_to(view, picker, list, plugin) do
    view
    |> element(picker)
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => plugin}})
  end

  defp node_key(view, card) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("##{card}")
    |> LazyHTML.attribute("data-node-key")
    |> List.first()
  end

  defp drop(view, card, list, index) do
    key = node_key(view, card)

    view
    |> element("#pipeline-list-before")
    |> render_hook("drop_node", %{"key" => key, "list" => list, "index" => index})
  end

  defp ids(view, list) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#pipeline-list-#{list} > [data-node-item] [id$='-title']")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  defp save(view, pipeline, extra \\ %{}) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" =>
        Map.merge(
          %{
            "name" => pipeline.name,
            "host_pattern" => pipeline.host_pattern,
            "priority" => "50"
          },
          extra
        )
    })
    |> render_submit()
  end

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]}
  }

  defp header(id), do: Map.put(@header, "id", id)

  test "renders the sections and On error with their stored nodes, ids from the path", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      create_pipeline(tenant, %{
        before: [header("req-a"), header("req-b")],
        implementation: [@upstream],
        after: [header("res-a")],
        on_error: [%{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 503}}]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-step-before-0[data-path='before/0']", "req-a")
    assert has_element?(view, "#pipeline-step-before-1", "req-b")
    assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='upstream']")
    assert has_element?(view, "#pipeline-step-after-0[data-path='after/0']", "res-a")
    assert has_element?(view, "#pipeline-step-on_error-0[data-plugin='respond']", "answer")

    assert has_element?(view, "#pipeline-section-before h3", "Before")
    assert has_element?(view, "#pipeline-section-implementation h3", "Implementation")
    assert has_element?(view, "#pipeline-section-after h3", "After")
    assert has_element?(view, "#pipeline-section-on_error h3", "On error")
    refute has_element?(view, "#pipeline-section-flow")
    refute has_element?(view, "#pipeline-section-on_receive")
    refute has_element?(view, "#pipeline-section-on_send")

    assert has_element?(view, "#pipeline-section-before #pipeline-step-before-0")
    assert has_element?(view, "#pipeline-section-after #pipeline-step-after-0")
    assert has_element?(view, "#pipeline-section-on_error #pipeline-step-on_error-0")

    for list <- ~w(before implementation after on_error) do
      refute has_element?(view, "#pipeline-list-#{list}-empty")
    end

    # Implementation's state is its pivot's kind; the pivot is a step card
    # holding the upstream call, and Implementation has no picker.
    assert has_element?(view, "#pipeline-section-implementation[data-state='upstream']")
    assert has_element?(view, "#pipeline-step-implementation-0 #pipeline-upstream-node")
    refute has_element?(view, "#pipeline-add-step-implementation")
    refute has_element?(view, "#pipeline-implementation-mode")
    refute has_element?(view, "#pipeline-implementation-pivot")
    refute has_element?(view, "#pipeline-implementation-wrap")
    # No drag handle, no move up or down; the delete button stays.
    refute has_element?(view, "#pipeline-step-implementation-0 .node-drag-handle")
    refute has_element?(view, "#pipeline-step-implementation-0-move-up")
    assert has_element?(view, "#pipeline-step-implementation-0-remove")

    # Each list is a SortableNodes drop target named by its key; the one
    # holding the pivot alone takes no drop.
    for list <- ~w(before after on_error) do
      assert has_element?(
               view,
               "#pipeline-list-#{list}[phx-hook='SortableNodes'][data-node-list='#{list}'][data-read-only='false']"
             )
    end

    assert has_element?(
             view,
             "#pipeline-list-implementation[data-node-list='implementation'][data-read-only='true']"
           )
  end

  test "a Continue pivot shows its own state", %{conn: conn, tenant: tenant} do
    pipeline =
      create_pipeline(tenant, %{
        before: [header("a")],
        implementation: [%{"id" => "continue", "type" => "continue"}]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='continue']")
    assert has_element?(view, "#pipeline-section-implementation[data-state='continue']")
    assert has_element?(view, "#pipeline-step-implementation-0-title", "Continue")
    assert has_element?(view, "#pipeline-step-implementation-0 #pipeline-upstream-node")
  end

  test "own steps in Implementation have its picker, without the pivots", %{
    conn: conn,
    tenant: tenant
  } do
    answering =
      create_pipeline(tenant, %{
        implementation: [
          %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
        ]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{answering.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-section-implementation[data-state='none']")
    assert has_element?(view, "#pipeline-add-step-implementation")
    refute has_element?(view, "#pipeline-upstream-node")
    refute has_element?(view, "#pipeline-implementation-empty")
    # A pivot cannot stand beside own steps: the picker offers neither.
    refute has_element?(view, "#pipeline-add-step-implementation option[value='continue']")
    refute has_element?(view, "#pipeline-add-step-implementation option[value='upstream']")

    empty = create_pipeline(tenant, %{implementation: [header("only")]})
    {:ok, view, _html} = live(conn, "/pipelines/#{empty.id}/flow?pipeline_layout=parallel")

    # Own steps that cannot make the response: the warning says so.
    assert has_element?(view, "#pipeline-section-implementation[data-state='empty']")
    assert has_element?(view, "#pipeline-implementation-empty", "no_response")
    refute has_element?(view, "#pipeline-add-step-implementation option[value='upstream']")

    # A private pipeline: no request reaches it, so nothing fails.
    helper = create_pipeline(tenant, %{implementation: [header("only")], private: true})
    {:ok, view, _html} = live(conn, "/pipelines/#{helper.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-section-implementation[data-state='empty']")
    refute has_element?(view, "#pipeline-implementation-empty")
  end

  test "deleting the pivot empties Implementation; its picker offers Continue and Upstream", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = create_pipeline(tenant, %{before: [header("a")], implementation: [@upstream]})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("#pipeline-step-implementation-0-remove") |> render_click()

    assert ids(view, "implementation") == []
    assert has_element?(view, "#pipeline-section-implementation[data-state='empty']")
    assert has_element?(view, "#pipeline-implementation-empty", "Nothing makes the response yet")

    # The pivots first, in their own group, then the other plugins.
    group = "#pipeline-add-step-implementation optgroup[label='Where the response comes from']"
    assert has_element?(view, "#{group} option[value='continue']")
    assert has_element?(view, "#{group} option[value='upstream']")
    assert has_element?(view, "#pipeline-add-step-implementation option[value='respond']")
    assert has_element?(view, "#pipeline-add-step-implementation option[value='container:try']")

    # Other pickers never offer a pivot.
    for picker <- ~w(before after on_error) do
      refute has_element?(view, "#pipeline-add-step-#{picker} option[value='continue']")
      refute has_element?(view, "#pipeline-add-step-#{picker} option[value='upstream']")
    end

    # Switching kind is delete and add: Continue now.
    add_step(view, "continue", "implementation")

    assert ids(view, "implementation") == ["1. continue · Continue"]
    assert has_element?(view, "#pipeline-section-implementation[data-state='continue']")
    refute has_element?(view, "#pipeline-add-step-implementation")
    refute has_element?(view, "#pipeline-implementation-empty")

    save(view, pipeline)
    assert Flow.pivot_kind(stored(pipeline, tenant)) == :continue
  end

  test "own steps added to an empty Implementation hide the pivots", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = create_pipeline(tenant, %{implementation: [@upstream]})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("#pipeline-step-implementation-0-remove") |> render_click()
    add_step(view, "respond", "implementation")

    assert ids(view, "implementation") == ["1. respond-1 · Respond"]
    assert has_element?(view, "#pipeline-section-implementation[data-state='none']")
    refute has_element?(view, "#pipeline-add-step-implementation option[value='continue']")
    refute has_element?(view, "#pipeline-add-step-implementation option[value='upstream']")
    refute has_element?(view, "#pipeline-add-step-implementation optgroup[label='Own steps']")

    # A pivot sent anyway (the picker holds no such option, so the event
    # goes straight to the editor) is refused beside the step, and logged.
    # The test build mutes Logger; the level is raised for the editor alone.
    raise_module_level(AlterneraProxyWeb.PipelinesLive.Editor, :warning)

    log =
      capture_log(fn ->
        view
        |> element("#pipeline-add-step-implementation")
        |> render_hook("add_step", %{
          "_target" => ["add_step", "implementation"],
          "add_step" => %{"implementation" => "upstream"}
        })
      end)

    assert log =~ "refused to add a upstream step"
    assert ids(view, "implementation") == ["1. respond-1 · Respond"]
  end

  test "a Try in an empty Implementation offers the pivots in its steps; a pivot there stands alone",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, %{implementation: [@upstream]})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("#pipeline-step-implementation-0-remove") |> render_click()
    add_step(view, "container:try", "implementation")

    try_key = node_key(view, "pipeline-step-implementation-0")
    try_list = try_key <> "/try"
    picker = "#pipeline-add-step-implementation-0-try"

    # Implementation holds a node: its own picker drops the pivots, the
    # Try's empty steps offer them.
    refute has_element?(view, "#pipeline-add-step-implementation option[value='upstream']")
    assert has_element?(view, "#{picker} option[value='continue']")
    assert has_element?(view, "#{picker} option[value='upstream']")

    add_step_to(view, picker, try_list, "upstream")

    assert has_element?(view, "#pipeline-section-implementation[data-state='upstream']")
    assert has_element?(view, "#pipeline-step-implementation-0-try-0[data-plugin='upstream']")
    assert has_element?(view, "#pipeline-step-implementation-0-try-0 #pipeline-upstream-node")
    # Nothing else beside the pivot: no picker in the Try's steps, none in
    # Implementation.
    refute has_element?(view, picker)
    refute has_element?(view, "#pipeline-add-step-implementation")
    # The Try's catches still take steps.
    assert has_element?(view, "#pipeline-add-step-implementation-0-catch-0")
  end

  test "each section's picker appends at its end", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, %{before: [header("first")], implementation: [@upstream]})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    add_step(view, "rewrite", "before")
    add_step(view, "rewrite", "after")
    add_step(view, "fail", "on_error")

    assert ids(view, "before") == ["1. first · Rewrite", "2. rewrite-1 · Rewrite"]
    assert ids(view, "implementation") == ["1. upstream · Upstream"]
    assert ids(view, "after") == ["1. rewrite-2 · Rewrite"]
    assert ids(view, "on_error") == ["1. fail-1 · Fail"]

    # No picker offers a pivot.
    for picker <- ~w(before after on_error) do
      refute has_element?(view, "#pipeline-add-step-#{picker} option[value='continue']")
      refute has_element?(view, "#pipeline-add-step-#{picker} option[value='upstream']")
    end
  end

  test "move up and move down stay within the section", %{conn: conn, tenant: tenant} do
    pipeline =
      create_pipeline(tenant, %{
        before: [header("a"), header("b")],
        implementation: [@upstream],
        after: [header("c")]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "#pipeline-step-before-0-move-up[disabled]")
    refute has_element?(view, "#pipeline-step-before-0-move-down[disabled]")
    # Before's last node no longer moves down past the pivot: a node changes
    # section by a drop.
    assert has_element?(view, "#pipeline-step-before-1-move-down[disabled]")
    assert has_element?(view, "#pipeline-step-after-0-move-up[disabled]")
    assert has_element?(view, "#pipeline-step-after-0-move-down[disabled]")

    view |> element("#pipeline-step-before-1-move-up") |> render_click()

    assert ids(view, "before") == ["1. b · Rewrite", "2. a · Rewrite"]
    assert ids(view, "implementation") == ["1. upstream · Upstream"]
    assert ids(view, "after") == ["1. c · Rewrite"]
    assert ids(view, "on_error") == []
  end

  test "a drop moves a node between sections; the save follows", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      create_pipeline(tenant, %{before: [header("a"), header("b")], implementation: [@upstream]})

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    drop(view, "pipeline-step-before-0", "on_error", 0)

    assert ids(view, "before") == ["1. b · Rewrite"]
    assert ids(view, "on_error") == ["1. a · Rewrite"]
    assert has_element?(view, "#pipeline-step-on_error-0[data-path='on_error/0']")

    # Within a list: the index is the place after the move.
    drop(view, "pipeline-step-on_error-0", "before", 1)
    assert ids(view, "before") == ["1. b · Rewrite", "2. a · Rewrite"]

    # To After: the response side.
    drop(view, "pipeline-step-before-1", "after", 0)
    assert ids(view, "before") == ["1. b · Rewrite"]
    assert ids(view, "after") == ["1. a · Rewrite"]

    # Implementation holding the pivot takes no other node.
    drop(view, "pipeline-step-after-0", "implementation", 0)
    assert ids(view, "implementation") == ["1. upstream · Upstream"]
    assert ids(view, "after") == ["1. a · Rewrite"]

    save(view, pipeline)

    stored = stored(pipeline, tenant)
    assert step_ids(stored.before) == ["b"]
    assert Flow.pivot_kind(stored) == :upstream
    assert step_ids(stored.after) == ["a"]
    assert stored.on_error == []
  end

  test "an empty section opens folded with its count; the chevron toggles it; adding a node unfolds it",
       %{
         conn: conn,
         tenant: tenant
       } do
    pipeline = create_pipeline(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    # On error has no steps: it opens folded, with its count. Implementation
    # holds its Upstream step and opens unfolded.
    assert has_element?(view, "#pipeline-section-on_error-body.hidden")
    assert has_element?(view, "#pipeline-section-on_error-collapse[aria-expanded='false']")
    assert has_element?(view, "#pipeline-section-on_error-count", "no steps")
    refute has_element?(view, "#pipeline-section-implementation-body.hidden")

    view |> element("#pipeline-section-on_error-collapse") |> render_click()

    refute has_element?(view, "#pipeline-section-on_error-body.hidden")
    refute has_element?(view, "#pipeline-section-on_error-count")
    assert has_element?(view, "#pipeline-section-on_error-collapse[aria-expanded='true']")
    # The other sections keep their own state.
    refute has_element?(view, "#pipeline-section-implementation-body.hidden")
    assert has_element?(view, "#pipeline-section-before-body.hidden")

    # The whole header line toggles too.
    view |> element("#pipeline-section-on_error-header") |> render_click()
    assert has_element?(view, "#pipeline-section-on_error-body.hidden")

    add_step(view, "respond", "on_error")

    refute has_element?(view, "#pipeline-section-on_error-body.hidden")
    assert has_element?(view, "#pipeline-step-on_error-0")
    # The browser is told to bring the new card into view.
    key = node_key(view, "pipeline-step-on_error-0")
    assert_push_event(view, "pipeline_scroll_to_node", %{key: ^key})

    view |> element("#pipeline-section-on_error-collapse") |> render_click()
    assert has_element?(view, "#pipeline-section-on_error-count", "1 step")

    view |> element("#pipeline-section-implementation-collapse") |> render_click()
    assert has_element?(view, "#pipeline-section-implementation-body.hidden")
    assert has_element?(view, "#pipeline-section-implementation-count", "1 step")
  end

  test "a drop to a list that does not exist changes nothing", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, %{before: [header("a")], implementation: [@upstream]})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    # The test build mutes Logger; the level is raised for the editor alone.
    raise_module_level(AlterneraProxyWeb.PipelinesLive.Editor, :warning)

    log = capture_log(fn -> drop(view, "pipeline-step-before-0", "nowhere", 0) end)

    assert log =~ "ignored drop_node"
    assert ids(view, "before") == ["1. a · Rewrite"]
    assert ids(view, "implementation") == ["1. upstream · Upstream"]
  end

  test "Transform and Script editors have no Runs on field", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    add_step(view, "transform", "before")
    add_step(view, "script", "after")

    assert has_element?(view, "#pipeline-step-before-0[data-plugin='transform']")
    assert has_element?(view, "#pipeline-step-after-0[data-plugin='script']")
    refute has_element?(view, "#pipeline-step-before-0-direction")
    refute has_element?(view, "#pipeline-step-after-0-direction")
    # The field's label; the section headings ("Runs on the request, on
    # its way in.") use the words too, so only the steps' cards are read.
    for card <- ["#pipeline-step-before-0", "#pipeline-step-after-0"] do
      refute view |> element(card) |> render() =~ "Runs on"
    end
  end

  test "a save refusal is shown at the node its step id names", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, %{before: [header("fine")], implementation: [@upstream]})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    # A Call step without a pipeline is refused by its plugin.
    add_step(view, "call", "after")
    capture_log(fn -> save(view, pipeline) end)

    assert has_element?(view, "#pipeline-step-after-0[data-error='true']")
    assert has_element?(view, "#pipeline-step-after-0-errors", "names the pipeline")
    refute has_element?(view, "#pipeline-step-before-0-errors")
    assert render(view) =~ "The pipeline was not saved: a step needs attention."
    assert stored(pipeline, tenant).after == []
  end

  test "the deadline is saved; one out of range is refused", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "label[for='pipeline_deadline_ms']", "Deadline (ms)")
    assert has_element?(view, "#pipeline_deadline_ms[value='10000']")

    save(view, pipeline, %{"deadline_ms" => "2500"})
    assert stored(pipeline, tenant).deadline_ms == 2500

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "#pipeline_deadline_ms[value='2500']")

    capture_log(fn -> save(view, pipeline, %{"deadline_ms" => "700000"}) end)
    assert stored(pipeline, tenant).deadline_ms == 2500
  end

  test "a step's On failure is saved as its error policy", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    add_step(view, "rewrite", "before")
    assert has_element?(view, "label[for='pipeline-step-before-0-on-error']", "On failure")

    assert has_element?(
             view,
             "#pipeline-step-before-0-on-error option[value='fail'][selected]",
             "on failure: fail"
           )

    assert has_element?(
             view,
             "#pipeline-step-before-0-on-error option[value='continue']",
             "on failure: go on"
           )

    key = node_key(view, "pipeline-step-before-0")

    view
    |> element("#pipeline-step-before-0-on-error")
    |> render_change(%{
      "_target" => ["step_on_error", key],
      "step_on_error" => %{key => "continue"}
    })

    assert has_element?(view, "#pipeline-step-before-0-continues", "Goes on after a failure")

    save(view, pipeline)
    assert [%{"on_error" => "continue"}] = stored(pipeline, tenant).before
  end

  describe "enabled switch" do
    # The switch sits in the heading, outside the form, and joins it
    # through the `form` attribute.
    test "lives in the heading and saves with the form", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(
               view,
               "#pipeline-editor-heading #pipeline_enabled[form='pipeline-editor-form'][checked]"
             )

      refute has_element?(view, "#pipeline-editor-form #pipeline_enabled")

      save(view, pipeline, %{"enabled" => "false"})
      refute stored(pipeline, tenant).enabled

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      refute has_element?(view, "#pipeline_enabled[checked]")

      save(view, pipeline, %{"enabled" => "true"})
      assert stored(pipeline, tenant).enabled
    end
  end

  describe "body index" do
    test "the selects show the stored setting, Auto by default", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{response_body_index: "off"})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "label[for='pipeline_request_body_index']", "Request body index")

      assert has_element?(
               view,
               "label[for='pipeline_response_body_index']",
               "Response body index"
             )

      for field <- ~w(request_body_index response_body_index),
          value <- ~w(auto always off) do
        assert has_element?(view, "#pipeline_#{field} option[value='#{value}']")
      end

      assert has_element?(view, "#pipeline_request_body_index option[value='auto'][selected]")
      assert has_element?(view, "#pipeline_response_body_index option[value='off'][selected]")
    end

    test "a changed setting is saved", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      assert pipeline.request_body_index == "auto"
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"request_body_index" => "always"}})
      |> render_change()

      save(view, pipeline, %{"request_body_index" => "always"})

      assert stored(pipeline, tenant).request_body_index == "always"
      assert stored(pipeline, tenant).response_body_index == "auto"
    end
  end

  describe "log failures" do
    test "the select shows the stored level", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{failure_log_level: "warning"})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "label[for='pipeline_failure_log_level']", "Log failures")

      assert has_element?(
               view,
               "#pipeline_failure_log_level[aria-describedby='pipeline_failure_log_level-hint']"
             )

      assert has_element?(view, "#pipeline_failure_log_level-hint", "step failures")

      for {value, label} <- [
            {"off", "Off"},
            {"debug", "Debug (default)"},
            {"info", "Info"},
            {"warning", "Warning"},
            {"error", "Error"}
          ] do
        assert has_element?(view, "#pipeline_failure_log_level option[value='#{value}']", label)
      end

      assert has_element?(view, "#pipeline_failure_log_level option[value='warning'][selected]")
    end

    test "a changed level is saved", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      assert pipeline.failure_log_level == "debug"
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline_failure_log_level option[value='debug'][selected]")

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"failure_log_level" => "error"}})
      |> render_change()

      save(view, pipeline, %{"failure_log_level" => "error"})

      assert stored(pipeline, tenant).failure_log_level == "error"

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      assert has_element?(view, "#pipeline_failure_log_level option[value='error'][selected]")
    end

    test "a level outside the list is shown as an error and not saved", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{failure_log_level: "info"})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      view
      |> element("#pipeline-editor-form")
      |> render_change(%{
        "pipeline" => %{
          "name" => pipeline.name,
          "host_pattern" => pipeline.host_pattern,
          "priority" => "50",
          "failure_log_level" => "loud"
        }
      })

      assert has_element?(view, "#pipeline_failure_log_level-error", "Log failures")
      assert stored(pipeline, tenant).failure_log_level == "info"
    end

    test "a new pipeline logs failures at debug", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/pipelines/new/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline_failure_log_level option[value='debug'][selected]")

      name = "Log failures #{System.unique_integer([:positive])}"

      view
      |> element("#pipeline-add-step-implementation")
      |> render_change(%{
        "_target" => ["add_step", "implementation"],
        "add_step" => %{"implementation" => "upstream"}
      })

      view
      |> form("#pipeline-editor-form", %{
        "pipeline" => %{
          "name" => name,
          "host_pattern" => "log-failures.example.com",
          "priority" => "50"
        }
      })
      |> render_submit()

      [created] =
        Pipeline
        |> Ash.Query.filter(name == ^name)
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      assert created.failure_log_level == "debug"
    end
  end

  describe "body limit" do
    test "a body limit and its over-limit policy are saved", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "label[for='pipeline_body_max_bytes']", "Body limit (bytes)")

      assert has_element?(
               view,
               "#pipeline_body_max_bytes[placeholder=\"Tenant cap\"]"
             )

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"body_max_bytes" => "8388608"}})
      |> render_change()

      assert has_element?(view, "label[for='pipeline_over_limit']", "Over the limit")

      assert has_element?(
               view,
               "#pipeline_over_limit option[value='refuse']",
               "Refuse — fail the body step"
             )

      assert has_element?(
               view,
               "#pipeline_over_limit option[value='bypass']",
               "Bypass — send the body on unchanged"
             )

      save(view, pipeline, %{"body_max_bytes" => "8388608", "over_limit" => "bypass"})

      stored = stored(pipeline, tenant)
      assert stored.body_max_bytes == 8_388_608
      assert stored.over_limit == "bypass"

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      assert has_element?(view, "#pipeline_body_max_bytes[value='8388608']")
      assert has_element?(view, "#pipeline_over_limit option[value='bypass'][selected]")
    end

    # The policy also decides a body not held for other reasons than the
    # pipeline's limit (the tenant's cap, transformations off, an event
    # stream), so the select does not wait for a limit.
    test "the over-limit select is shown whatever the limit", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline_body_max_bytes")
      assert has_element?(view, "#pipeline_over_limit")

      for limit <- ["0", "1024", ""] do
        view
        |> form("#pipeline-editor-form", %{"pipeline" => %{"body_max_bytes" => limit}})
        |> render_change()

        assert has_element?(view, "#pipeline_over_limit")
      end
    end

    test "clearing the limit unsets it", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{body_max_bytes: 4096, over_limit: "bypass"})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(view, "#pipeline_body_max_bytes[value='4096']")

      save(view, pipeline, %{"body_max_bytes" => ""})

      assert stored(pipeline, tenant).body_max_bytes == nil
    end

    test "a limit above the in-memory hold saves with refuse", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{body_max_bytes: 4096})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      over = Defaults.in_memory_hold_max_bytes() + 1

      assert has_element?(view, "#pipeline_body_max_bytes[min='0']")
      refute has_element?(view, "#pipeline_body_max_bytes[max]")

      view
      |> form("#pipeline-editor-form", %{
        "pipeline" => %{"body_max_bytes" => "#{over}", "over_limit" => "refuse"}
      })
      |> render_change()

      refute has_element?(view, "#pipeline_body_max_bytes-error")
      refute has_element?(view, "#pipeline_over_limit-error")

      save(view, pipeline, %{"body_max_bytes" => "#{over}", "over_limit" => "refuse"})

      stored = stored(pipeline, tenant)
      assert stored.body_max_bytes == over
      assert stored.over_limit == "refuse"
    end

    test "0 saves as no limit", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{body_max_bytes: 4096})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"body_max_bytes" => "0"}})
      |> render_change()

      refute has_element?(view, "#pipeline_body_max_bytes-error")

      save(view, pipeline, %{"body_max_bytes" => "0"})

      assert stored(pipeline, tenant).body_max_bytes == 0
    end

    test "a negative limit is shown as an error and not saved", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{body_max_bytes: 4096})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"body_max_bytes" => "-1"}})
      |> render_change()

      assert has_element?(view, "#pipeline_body_max_bytes-error", "Body limit")

      capture_log(fn -> save(view, pipeline, %{"body_max_bytes" => "-1"}) end)
      assert stored(pipeline, tenant).body_max_bytes == 4096
    end

    test "a limit above the in-memory hold saves with bypass", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{body_max_bytes: 4096})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      over = Defaults.in_memory_hold_max_bytes() + 1
      params = %{"body_max_bytes" => "#{over}", "over_limit" => "bypass"}

      view
      |> form("#pipeline-editor-form", %{"pipeline" => params})
      |> render_change()

      refute has_element?(view, "#pipeline_over_limit-error")

      save(view, pipeline, params)

      stored = stored(pipeline, tenant)
      assert stored.body_max_bytes == over
      assert stored.over_limit == "bypass"
    end
  end
end
