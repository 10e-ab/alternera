defmodule AlterneraWeb.PipelinesLive.FlowTestEditDraftsTest do
  @moduledoc """
  A test on the flow, with a draft: unsaved changes ask before they go; a
  test changed elsewhere offers Read it again and Keep my changes; New test
  opens an empty one; nothing touches the pipeline; Parallel's Edit goes to
  the canvas; and the Workbench's flow tab and test editor host it too.

  Split from `AlterneraWeb.PipelinesLive.FlowTestEditTest` so that ExUnit
  runs the parts side by side; the setup and helpers are
  `AlterneraWeb.FlowTestEditHelpers`. Each test's editing session is keyed
  by its own pipeline and carries its opener's `$callers`.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import AlterneraWeb.FlowTestEditHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests
  alias AlterneraWeb.Workbench

  @p "#pipeline-flow-pte"
  @bar "#pipeline-flow-test-bar"
  @step_path "implementation/0"
  @call_path "before/0"

  setup :setup_flow_test_edit

  describe "with unsaved changes" do
    setup ctx do
      view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)
      rename(view, "Changed")
      {:ok, view: view}
    end

    test "Done asks; Keep editing keeps the draft, Discard and close ends", %{view: view} do
      click(view, "#{@bar}-done")
      assert has_element?(view, "#{@bar}-warning", "unsaved changes")

      click(view, "#{@bar}-stay")
      refute has_element?(view, "#{@bar}-warning")
      assert has_element?(view, "#{@p}-name[value='Changed']")

      click(view, "#{@bar}-done")
      click(view, "#{@bar}-discard")
      refute has_element?(view, @bar)
    end

    test "a node picked keeps the draft, without asking", %{view: view} do
      node_at(view, "request")
      refute has_element?(view, "#{@bar}-warning")
      assert has_element?(view, "#{@p}-dirty")
    end

    test "the guard's hook is on while they last", %{view: view} do
      assert has_element?(view, "#{@bar}-unsaved[phx-hook='UnsavedGuard']")
      click(view, "#{@p}-discard")
      refute has_element?(view, "#{@bar}-unsaved")
    end

    test "another tab asks, and goes there on Discard", %{view: view} do
      click(view, "#pipeline-flow-mode button[phx-value-tab='history']")
      assert has_element?(view, "#{@bar}-warning")
      assert has_element?(view, "#pipeline-flow-tests-panel")

      click(view, "#{@bar}-discard")
      refute has_element?(view, @bar)
      refute has_element?(view, "#pipeline-flow-tests-panel")
    end

    test "Text edits the test, as YAML, and the diagram comes back", ctx do
      %{view: view} = ctx

      render_hook(view, "flow_layout", %{"layout" => "text"})
      assert has_element?(view, "#pipeline-flow[data-layout=text]")
      assert has_element?(view, "[id$=pipeline-test-text-source]")
      refute has_element?(view, "#pipeline-flow-parallel")

      text = view |> element("[id$=pipeline-test-text-source]") |> render()
      assert text =~ "expectations:"

      view
      |> element("[id$=pipeline-test-text]")
      |> render_hook("pipeline_test_text_change", %{"text" => "name: Renamed in text\n"})

      assert has_element?(view, "#pipeline-flow-test-bar-name", "Renamed in text")
      assert has_element?(view, "[id$=pipeline-test-text-source]")

      render_hook(view, "flow_layout", %{"layout" => "canvas"})
      assert has_element?(view, "#pipeline-flow[data-layout=canvas]")
      assert has_element?(view, "#pipeline-flow-test-bar-name", "Renamed in text")
      refute has_element?(view, "#{@bar}-warning")
    end

    test "text that cannot be read changes nothing", ctx do
      %{view: view} = ctx
      render_hook(view, "flow_layout", %{"layout" => "text"})
      name = view |> element("#pipeline-flow-test-bar-name") |> render()

      view
      |> element("[id$=pipeline-test-text]")
      |> render_hook("pipeline_test_text_change", %{"text" => "name: [\n"})

      assert_push_event(view, "pipeline_test_text:diagnostics", %{diagnostics: [_ | _]})
      assert view |> element("#pipeline-flow-test-bar-name") |> render() == name
      assert has_element?(view, "[id$=pipeline-test-text-unreadable][phx-hook=UnsavedGuard]")

      view
      |> element("[id$=pipeline-test-text]")
      |> render_hook("pipeline_test_text_change", %{"text" => "name: Readable\n"})

      refute has_element?(view, "[id$=pipeline-test-text-unreadable]")
    end

    test "Parallel edits the test, in columns", %{view: view} do
      render_hook(view, "flow_layout", %{"layout" => "parallel"})
      assert has_element?(view, "#pipeline-flow[data-test-editing=true]")
      assert has_element?(view, "#pipeline-flow[data-layout=parallel]")
      refute has_element?(view, "#pipeline-editor-form")
    end

    test "picking another test asks, and opens it on Discard", ctx do
      {:ok, other} =
        PipelineTests.save_from_exchange(
          ctx.exchange.id,
          ctx.pipeline.id,
          ctx.admin,
          ctx.tenant.id
        )

      view = ctx.view
      click(view, "#pipeline-flow-tests-run")
      pick(view, other)
      assert has_element?(view, "#{@bar}-warning")

      click(view, "#{@bar}-discard")
      assert has_element?(view, @bar)
      assert has_element?(view, "#{@p}-name[value='#{other.name}']")
    end
  end

  describe "a test changed elsewhere, with unsaved changes" do
    setup ctx do
      view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)
      rename(view, "Mine")

      stored(ctx, ctx.saved)
      |> Ash.Changeset.for_update(:update, %{name: "Theirs"})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      click(view, "#{@p}-save")
      {:ok, view: view}
    end

    test "the save is refused, and the editor says why", %{view: view} = ctx do
      assert has_element?(view, "#{@p}-changed-elsewhere")
      assert has_element?(view, "#{@p}-name[value='Mine']")
      assert stored(ctx, ctx.saved).name == "Theirs"
    end

    test "Read it again takes the saved test", %{view: view} = ctx do
      click(view, "#{@p}-read-stored")

      refute has_element?(view, "#{@p}-changed-elsewhere")
      assert has_element?(view, "#{@p}-name[value='Theirs']")
      refute has_element?(view, "#{@p}-dirty")
      assert stored(ctx, ctx.saved).name == "Theirs"
    end

    test "Keep my changes saves them over it", %{view: view} = ctx do
      click(view, "#{@p}-keep-mine")

      refute has_element?(view, "#{@p}-changed-elsewhere")
      assert has_element?(view, "#{@p}-name[value='Mine']")
      click(view, "#{@p}-save")

      assert stored(ctx, ctx.saved).name == "Mine"
    end
  end

  test "New test opens it; saved, it joins the list", ctx do
    view = open_tests(ctx.conn, ctx.pipeline)
    click(view, "#pipeline-flow-tests-new")

    assert has_element?(view, "#{@bar}-name", "New test")
    rename(view, "By hand")
    click(view, "#{@p}-save")
    assert has_element?(view, "#{@p}-error", "take its result as expectations")

    node_at(view, "request")

    view
    |> form("#{@p}-request-form", %{"input" => %{"url" => "http://parts.example/parts/1"}})
    |> render_change()

    click(view, "#{@p}-run")
    render_async(view, 10_000)
    click(view, "#{@p}-take")
    click(view, "#{@p}-save")

    assert has_element?(view, "#{@bar}-name", "By hand")

    {:ok, tests} =
      PipelineTest.list_for_pipeline(ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)

    new = Enum.find(tests, &(&1.name == "By hand"))
    assert has_element?(view, "#pipeline-flow-test-#{new.id}")
  end

  test "New test opens it on a pipeline with no tests yet", ctx do
    Ash.destroy!(stored(ctx, ctx.saved), authorize?: false, tenant: ctx.tenant.id)

    view = open_tests(ctx.conn, ctx.pipeline)
    assert has_element?(view, "#pipeline-flow-tests-none")

    click(view, "#pipeline-flow-tests-new")

    assert has_element?(view, "#{@bar}-name", "New test")
  end

  test "the pipeline and its draft are left alone", ctx do
    before = Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
    key = Sessions.key(ctx.tenant.id, :pipeline, ctx.pipeline.id)

    view = ctx.conn |> open_tests(ctx.pipeline) |> edit(ctx.saved)

    node_at(view, @call_path)
    click(view, "#{@p}-step-add-called")
    click(view, "#{@p}-run")
    render_async(view, 10_000)
    click(view, "#{@p}-save")
    render_async(view, 10_000)

    assert [_called] = step_assertions(ctx, ctx.saved)
    assert Sessions.lookup(key) == nil

    now = Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)

    assert Map.take(now, [:updated_at, :revision, :implementation]) ==
             Map.take(before, [:updated_at, :revision, :implementation])

    click(view, "#{@bar}-done")
    assert has_element?(view, "#pipeline-flow-test-edit")
  end

  test "Parallel: the footer's Edit goes to the canvas", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/pipelines/#{ctx.pipeline}/flow")
    render_hook(view, "flow_layout", %{"layout" => "parallel"})
    click(view, "#pipeline-flow-mode-tests")
    render_async(view, 10_000)

    click(view, "#pipeline-flow-test-edit")

    assert has_element?(view, @bar)
    refute has_element?(view, "#pipeline-editor-form")
    assert has_element?(view, "[id='pipeline-flow-node-#{@step_path}']")
  end

  describe "in the Workbench's flow tab" do
    setup ctx do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})

      render_hook(view, "init", %{
        "url" => "http://localhost/pipelines?pipeline_tab=tests",
        "stored" => nil
      })

      key = "pipeline-flow:#{ctx.pipeline.id}"
      render_hook(view, "open", %{"item" => key})
      render_async(view, 10_000)

      id = "#" <> Workbench.item_dom_id(key) <> "-flow"
      click(view, "#{id}-test-edit")

      {:ok,
       view: view, id: id, pte: "#p0-" <> Workbench.item_dom_id(key) <> "-flow-pte", key: key}
    end

    test "a step's assertion is added and saved on the test",
         %{view: view, id: id, pte: pte} = ctx do
      assert has_element?(view, "#{id}-test-bar")
      view |> element(id) |> render_hook("select_node", %{"path" => @call_path})
      click(view, "#{pte}-step-add-called")
      click(view, "#{pte}-save")

      assert [%{"type" => "step_called"}] = step_assertions(ctx, ctx.saved)
      assert has_element?(view, "#{id}-tests-notice", "Saved test")
    end

    # A review's verdict (Accept, Ignore) writes the test while the flow's
    # editor has it open; a save from the old copy would be stale.
    test "the review closing reads the open test again", %{view: view, pte: pte} = ctx do
      render_hook(view, "open_test_review", %{
        "pipeline" => to_string(ctx.pipeline.id),
        "tenant" => to_string(ctx.tenant.id),
        "mode" => "failures"
      })

      stored(ctx, ctx.saved)
      |> Ash.Changeset.for_update(:update, %{name: "Fixed by the review"})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      send(view.pid, {:pipeline_test_review_closed})
      assert has_element?(view, "#{pte}-name[value='Fixed by the review']")

      rename(view, "Mine", "#{pte}-heading-form")
      click(view, "#{pte}-save")

      refute has_element?(view, "#{pte}-error")
      assert stored(ctx, ctx.saved).name == "Mine"
    end

    test "the review closing over unsaved changes keeps them and says so",
         %{view: view, pte: pte} = ctx do
      rename(view, "Mine", "#{pte}-heading-form")

      render_hook(view, "open_test_review", %{
        "pipeline" => to_string(ctx.pipeline.id),
        "tenant" => to_string(ctx.tenant.id),
        "mode" => "failures"
      })

      stored(ctx, ctx.saved)
      |> Ash.Changeset.for_update(:update, %{name: "Fixed by the review"})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      send(view.pid, {:pipeline_test_review_closed})

      assert has_element?(view, "#{pte}-changed-elsewhere")
      assert has_element?(view, "#{pte}-name[value='Mine']")
    end

    test "closing the tab asks; Discard and close closes it", %{
      view: view,
      id: id,
      pte: pte,
      key: key
    } do
      rename(view, "From the tab", "#{pte}-heading-form")

      view |> render_hook("close", %{"key" => key})
      assert has_element?(view, "#{id}-test-bar-warning")

      click(view, "#{id}-test-bar-discard")
      refute has_element?(view, id)
    end
  end

  describe "the Workbench's test editor" do
    test "a review closed over its pipeline reads the test again", ctx do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
      render_hook(view, "open", %{"item" => "pipeline-test:#{ctx.saved.id}"})
      render_async(view, 10_000)

      render_hook(view, "open_test_review", %{
        "pipeline" => to_string(ctx.pipeline.id),
        "tenant" => to_string(ctx.tenant.id),
        "mode" => "failures"
      })

      stored(ctx, ctx.saved)
      |> Ash.Changeset.for_update(:update, %{name: "Fixed by the review"})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      send(view.pid, {:pipeline_test_review_closed})
      assert has_element?(view, "#p0-pte-name[value='Fixed by the review']")

      rename(view, "Kept", "#p0-pte-heading-form")
      click(view, "#p0-pte-save")
      assert stored(ctx, ctx.saved).name == "Kept"
    end

    test "shows a step's assertions and keeps them on save", ctx do
      expectations = stored(ctx, ctx.saved).expectations

      called = %{
        "id" => Ecto.UUID.generate(),
        "type" => "step_called",
        "enabled" => true,
        "pipeline_id" => to_string(ctx.pipeline.id),
        "step_id" => "lookup",
        "operator" => "never",
        "value" => 0
      }

      {:ok, _test} =
        stored(ctx, ctx.saved)
        |> Ash.Changeset.for_update(:update, %{
          expectations: Map.update!(expectations, "assertions", &(&1 ++ [called]))
        })
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})

      render_hook(view, "init", %{"url" => "http://localhost/pipelines", "stored" => nil})
      key = "pipeline-test:#{ctx.saved.id}"
      render_hook(view, "open", %{"item" => key})
      render_async(view, 10_000)

      click(view, "#p0-pte-tabs [data-tab-item][phx-value-tab='expectations']")
      assert render(view) =~ "Called"
      assert render(view) =~ "Step lookup"

      rename(view, "Kept", "#p0-pte-heading-form")
      click(view, "#p0-pte-save")

      assert stored(ctx, ctx.saved).name == "Kept"
      assert [%{"type" => "step_called", "operator" => "never"}] = step_assertions(ctx, ctx.saved)
    end
  end
end
