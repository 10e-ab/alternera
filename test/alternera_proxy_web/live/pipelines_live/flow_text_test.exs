defmodule AlterneraProxyWeb.PipelinesLive.FlowTextTest do
  @moduledoc """
  The flow's Text layout (`FlowParallel`, `Editor.TextMode`): the pipeline
  as YAML in place of the canvas, the preview beside it; a change that
  reads goes into the draft, one that does not comes back with its line;
  History compares as text.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-text-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Text #{System.unique_integer([:positive])}",
          host_pattern: "text-#{tenant.id}.example.com",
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

  defp text_layout(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    view |> element("#pipeline-flow-layout-text") |> render_click()
    view
  end

  defp current_text(view) do
    view
    |> element("#pipeline-text-source")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
  end

  test "Text draws the pipeline as YAML in place of the canvas, the preview beside it", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = text_layout(conn, pipeline)

    assert has_element?(view, "#pipeline-flow[data-layout='text']")
    assert has_element?(view, "#pipeline-text[phx-hook='YamlText'][data-events='pipeline_text']")
    assert has_element?(view, "[data-editor-column='preview']")
    # No cards: the text is the editor.
    refute has_element?(view, "[data-pipeline-step]")
    assert has_element?(view, ".alternera-flow-viewport.hidden")
    # Save submits the editor's form, hidden here.
    assert has_element?(view, "#pipeline-flow-parallel-save[form='pipeline-editor-form']")

    text = current_text(view)
    assert text =~ "name: #{pipeline.name}"
    assert text =~ "priority: 50"
    assert text =~ "- id: tag\n    plugin: rewrite"

    # Back to the canvas from Horizontal or Vertical.
    render_hook(view, "flow_layout", %{"layout" => "canvas"})
    refute has_element?(view, "#pipeline-text")
  end

  test "text that reads goes into the draft, and Save stores it", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = text_layout(conn, pipeline)

    text =
      view
      |> current_text()
      |> String.replace("priority: 50", "priority: 75")
      |> String.replace("after: []", "after:\n  - plugin: rewrite\n    id: late-tag\n")

    view
    |> element("#pipeline-text")
    |> render_hook("pipeline_text_change", %{"text" => text})

    assert_push_event(view, "pipeline_text:diagnostics", %{diagnostics: _})

    # The draft holds it: Parallel's cards show the new step.
    view |> element("#pipeline-flow-layout-parallel") |> render_click()
    assert has_element?(view, ~s|[data-pipeline-step][data-step-id="late-tag"]|)
    view |> element("#pipeline-flow-layout-text") |> render_click()

    view |> form("#pipeline-editor-form") |> render_submit()

    stored = Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false)
    assert stored.priority == 75
    assert [%{"id" => "late-tag", "plugin" => "rewrite"}] = stored.after
  end

  test "text that does not read asks before the page is left, until it reads", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = text_layout(conn, pipeline)
    text = current_text(view)
    refute has_element?(view, "#pipeline-text-unreadable")

    view
    |> element("#pipeline-text")
    |> render_hook("pipeline_text_change", %{"text" => text <> "bogus: 1\n"})

    assert has_element?(view, "#pipeline-text-unreadable[phx-hook=UnsavedGuard]")

    view |> element("#pipeline-text") |> render_hook("pipeline_text_change", %{"text" => text})

    refute has_element?(view, "#pipeline-text-unreadable")
  end

  test "text that does not read changes nothing and comes back with its line", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = text_layout(conn, pipeline)
    text = current_text(view) <> "bogus: 1\n"

    view
    |> element("#pipeline-text")
    |> render_hook("pipeline_text_change", %{"text" => text})

    line = text |> String.split("\n") |> Enum.find_index(&(&1 == "bogus: 1")) |> Kernel.+(1)

    assert_push_event(view, "pipeline_text:diagnostics", %{
      diagnostics: [%{line: ^line, severity: "error", message: "Unknown field \"bogus\"" <> _}]
    })

    view |> element("#pipeline-flow-layout-parallel") |> render_click()

    assert view
           |> element("#pipeline-editor-form [name='pipeline[priority]']")
           |> render() =~ ~s(value="50")
  end

  test "the save check's errors come back on the step's line", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = text_layout(conn, pipeline)

    text =
      view
      |> current_text()
      |> String.replace(
        "    plugin: rewrite\n",
        "    plugin: rewrite\n    configuration:\n      rewrites: 12\n"
      )

    view
    |> element("#pipeline-text")
    |> render_hook("pipeline_text_change", %{"text" => text})

    line = text |> String.split("\n") |> Enum.find_index(&(&1 == "  - id: tag")) |> Kernel.+(1)

    assert_push_event(view, "pipeline_text:diagnostics", %{diagnostics: diagnostics})
    assert Enum.any?(diagnostics, &match?(%{line: ^line, message: "Step tag: " <> _}, &1))
  end

  describe "the banner over the text" do
    defp change(view, text) do
      view |> element("#pipeline-text") |> render_hook("pipeline_text_change", %{"text" => text})
      # The session's own check comes after, and must not take the banner.
      :sys.get_state(view.pid)
      render(view)
    end

    defp banner, do: "[id$='editing-session-errors']"

    test "names the field, and follows the text as it changes",
         %{conn: conn, pipeline: pipeline} do
      view = text_layout(conn, pipeline)
      text = current_text(view)
      refute has_element?(view, banner())

      change(view, String.replace(text, "deadline_ms: 10000", ~s(deadline_ms: "soon")))
      assert has_element?(view, banner(), "deadline_ms: is invalid")

      # Another line wrong: text that does not read never reaches the session.
      change(view, text <> "bogus_key: 1\n")
      assert has_element?(view, banner(), ~s(Unknown field "bogus_key"))
      refute has_element?(view, banner(), "is invalid")

      change(view, text)
      refute has_element?(view, banner())
    end

    # A keyed element that comes or goes ahead of the editor makes LiveView's
    # patch move the editor's element, and a moved element loses the focus
    # in the middle of typing: what is ahead of it never changes.
    test "comes and goes without moving the editor", %{conn: conn, pipeline: pipeline} do
      view = text_layout(conn, pipeline)
      text = current_text(view)

      ahead = fn ->
        ids =
          view
          |> element("[id$='pipeline-editor-column-text']")
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("[id$='pipeline-editor-column-text'] > [id]")
          |> Enum.map(&(&1 |> LazyHTML.attribute("id") |> hd()))

        Enum.take_while(ids, &(&1 != "pipeline-text"))
      end

      clean = ahead.()
      change(view, text <> "deadline_ms: [oops\n")
      assert has_element?(view, banner())
      assert has_element?(view, "#pipeline-text-unreadable")
      assert ahead.() == clean

      change(view, text)
      refute has_element?(view, banner())
      assert ahead.() == clean
    end

    # The Parallel layout's steps column holds the same banner ahead of
    # the steps, on the same terms.
    test "in the Parallel layout comes and goes without moving the steps",
         %{conn: conn, pipeline: pipeline} do
      view = text_layout(conn, pipeline)
      text = current_text(view)
      column = "[id$='pipeline-editor-pipeline-content']"

      ahead = fn ->
        view
        |> element(column)
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(column <> " > [id]")
        |> Enum.map(&(&1 |> LazyHTML.attribute("id") |> hd()))
        |> Enum.take(1)
      end

      view |> element("#pipeline-flow-layout-parallel") |> render_click()
      clean = ahead.()
      refute has_element?(view, banner())

      view |> element("#pipeline-flow-layout-text") |> render_click()
      change(view, String.replace(text, "deadline_ms: 10000", ~s(deadline_ms: "soon")))
      view |> element("#pipeline-flow-layout-parallel") |> render_click()
      assert has_element?(view, banner(), "deadline_ms")
      assert ahead.() == clean
    end

    test "counts the lines when there are several", %{conn: conn, pipeline: pipeline} do
      view = text_layout(conn, pipeline)

      change(view, current_text(view) <> "bogus_one: 1\nbogus_two: 2\n")
      assert has_element?(view, banner(), "Fix the 2 marked lines.")
    end

    test "says YAML that cannot be read in plain words, on its line",
         %{conn: conn, pipeline: pipeline} do
      view = text_layout(conn, pipeline)
      text = current_text(view) <> "deadline_ms: [oops\n"
      line = length(String.split(text, "\n")) - 1

      change(view, text)

      message =
        "YAML could not be read on line #{line}: check brackets, quotes and indentation."

      assert_push_event(view, "pipeline_text:diagnostics", %{
        diagnostics: [%{line: ^line, message: ^message}]
      })

      assert has_element?(view, banner(), message)
      refute render(view) =~ "yamerl"
    end
  end

  test "text put back as it was saved has nothing to save or discard", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = text_layout(conn, pipeline)
    saved = current_text(view)

    change = fn text ->
      view |> element("#pipeline-text") |> render_hook("pipeline_text_change", %{"text" => text})
      assert_push_event(view, "pipeline_text:diagnostics", %{diagnostics: _})
      render(view)
    end

    change.(String.replace(saved, "priority: 50", "priority: 75"))
    refute has_element?(view, "#pipeline-flow-parallel-save[disabled]")
    assert has_element?(view, "[id$='editing-discard']")

    change.(saved)
    assert has_element?(view, "#pipeline-flow-parallel-save[disabled]")
    refute has_element?(view, "[id$='editing-discard']")
  end

  describe "the editor on the History tab" do
    @reading_note "Read-only on this tab: change the pipeline on Configuration."

    test "tells someone who may write why it is locked", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} =
        live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=text&pipeline_tab=history")

      assert has_element?(view, "[id$='pipeline-editor-read-only-note']", @reading_note)
      assert has_element?(view, "#pipeline-text[data-read-only='true']")

      view |> element("#pipeline-flow-mode [phx-value-tab='configuration']") |> render_click()
      refute has_element?(view, "[id$='pipeline-editor-read-only-note']")
    end

    test "keeps the access sentence for someone who may not", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      member = MaskingFixtures.member(tenant, "log_viewer")

      {:ok, view, _html} =
        live(
          log_in_user(conn, member),
          ~p"/pipelines/#{pipeline}/flow?pipeline_layout=text&pipeline_tab=history"
        )

      assert has_element?(
               view,
               "[id$='pipeline-editor-read-only-note']",
               "Read-only: changing pipelines needs the tenant admin role."
             )
    end
  end

  test "?pipeline_layout= opens the layout it names, and the page keeps it in step", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=text")
    assert has_element?(view, "#pipeline-flow[data-layout='text'][data-sync-url='page']")
    assert has_element?(view, "#pipeline-text")

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")
    assert has_element?(view, "#pipeline-flow[data-layout='parallel'] #pipeline-editor-form")

    # Horizontal and Vertical are the canvas hook's, handed over.
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=vertical")

    assert has_element?(
             view,
             "#pipeline-flow[data-layout='canvas'][data-url-orientation='vertical']"
           )

    # Not for an earlier revision: the canvas.
    pipeline
    |> Ash.Changeset.for_update(:update, %{priority: 60})
    |> Ash.update!(authorize?: false, tenant: tenant.id)

    {:ok, view, _html} =
      live(conn, ~p"/pipelines/#{pipeline}/flow?revision=1&pipeline_layout=text")

    assert has_element?(view, "#pipeline-flow[data-layout='canvas']")
  end

  test "a layout picked goes into the address, beside the other pages' parameters", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?monitor_tab=ws")

    # The canvas hook tells the page what is drawn.
    view |> element("#pipeline-flow") |> render_hook("flow_url_layout", %{"layout" => "vertical"})
    assert_patch(view, "/pipelines/#{pipeline.id}/flow?monitor_tab=ws&pipeline_layout=vertical")

    # The navbar carries it, with the rest.
    assert has_element?(
             view,
             ~s|header a[href="/monitor?monitor_tab=ws&pipeline_layout=vertical"]|
           )
  end

  test "a Workbench flow tab opens with the layout the page's address carries", %{
    conn: conn,
    pipeline: pipeline
  } do
    set_feature_flag(:workbench_enabled, true)

    {:ok, view, _html} = live_isolated(conn, AlterneraProxyWeb.WorkbenchLive, session: %{})

    render_hook(view, "init", %{
      "url" => "http://localhost/pipelines?pipeline_layout=text",
      "stored" => nil
    })

    key = "pipeline-flow:#{pipeline.id}"
    flow = "#" <> AlterneraProxyWeb.Workbench.item_dom_id(key) <> "-flow"
    render_hook(view, "open", %{"item" => key})

    assert has_element?(view, "#{flow}[data-layout='text'][data-sync-url='browser']")

    # Horizontal or Vertical goes to the canvas hook.
    render_hook(view, "page", %{"url" => "http://localhost/pipelines?pipeline_layout=vertical"})
    render_hook(view, "close", %{"key" => key})
    render_hook(view, "open", %{"item" => key})
    assert has_element?(view, "#{flow}[data-layout='canvas'][data-url-orientation='vertical']")
  end

  describe "Parallel and Text in Tests" do
    # The buttons sit in the hook's phx-update="ignore" controls: the root's
    # data-layouts-off is what turns them off after the first render, and
    # data-layout what it marks (`FlowCanvas` applyOrientation).
    test "are off until a test is shown, then follow the test's layout", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      refute has_element?(view, "#pipeline-flow[data-layouts-off]")

      view |> element("#pipeline-flow-mode-tests") |> render_click()
      assert has_element?(view, "#pipeline-flow[data-layouts-off^='Open or create a test']")

      view |> element("#pipeline-flow-tests-new") |> render_click()
      refute has_element?(view, "#pipeline-flow[data-layouts-off]")

      render_click(view, "flow_layout", %{"layout" => "text"})
      assert has_element?(view, "#pipeline-flow[data-layout='text']")
    end

    test "a first render in Tests with no test draws them disabled", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=tests")

      assert has_element?(view, "#pipeline-flow-layout-parallel[disabled]")
      assert has_element?(view, "#pipeline-flow-layout-text[disabled]")
    end
  end

  describe "the tab the page's address carries" do
    defp flow_tab(conn, pipeline, url, id \\ nil) do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(conn, AlterneraProxyWeb.WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => url, "stored" => nil})

      key = "pipeline-flow:#{id || pipeline.id}"
      render_hook(view, "open", %{"item" => key})

      {view,
       "#" <> AlterneraProxyWeb.Workbench.item_dom_id("pipeline-flow:#{pipeline.id}") <> "-flow"}
    end

    test "opens on it, and the root names the tab for the hook",
         %{conn: conn, pipeline: pipeline} do
      for tab <- ~w(tests executions history) do
        {view, flow} = flow_tab(conn, pipeline, "http://localhost/pipelines?pipeline_tab=#{tab}")

        assert has_element?(view, "#{flow}-mode-#{tab}[aria-checked='true']")
        assert has_element?(view, "#{flow}[data-pipeline-tab='#{tab}'][data-sync-url='browser']")
      end
    end

    test "a click changes what the root names, Configuration nothing",
         %{conn: conn, pipeline: pipeline} do
      {view, flow} = flow_tab(conn, pipeline, "http://localhost/pipelines")
      refute has_element?(view, "#{flow}[data-pipeline-tab]")

      view |> element("#{flow}-mode-executions") |> render_click()
      assert has_element?(view, "#{flow}[data-pipeline-tab='executions']")

      view |> element("#{flow}-mode button[phx-value-tab='configuration']") |> render_click()
      refute has_element?(view, "#{flow}[data-pipeline-tab]")
    end

    test "an unknown value opens Configuration", %{conn: conn, pipeline: pipeline} do
      {view, flow} = flow_tab(conn, pipeline, "http://localhost/pipelines?pipeline_tab=nope")
      refute has_element?(view, "#{flow}[data-pipeline-tab]")
    end

    test "a flow opened on an exchange stays on Configuration",
         %{conn: conn, pipeline: pipeline} do
      exchange = Ecto.UUID.generate()

      {view, flow} =
        flow_tab(
          conn,
          pipeline,
          "http://localhost/pipelines?pipeline_tab=tests",
          "#{pipeline.id}?exchange=#{exchange}"
        )

      assert has_element?(view, flow)
      refute has_element?(view, "#{flow}[data-pipeline-tab]")
    end
  end

  test "this client's own change is not written back over the text", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = text_layout(conn, pipeline)
    text = String.replace(current_text(view), "priority: 50", "priority: 51  # mine")

    view
    |> element("#pipeline-text")
    |> render_hook("pipeline_text_change", %{"text" => text})

    assert_push_event(view, "pipeline_text:diagnostics", %{})
    # The session's answer to the change reaches the page as a message.
    _ = render(view)
    refute_push_event(view, "pipeline_text:set", %{}, 300)
  end

  test "a save's fresh copy of the draft leaves the text as typed", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    view = text_layout(conn, pipeline)
    text = String.replace(current_text(view), "priority: 50", "priority: 52  # mine")

    view
    |> element("#pipeline-text")
    |> render_hook("pipeline_text_change", %{"text" => text})

    view |> form("#pipeline-editor-form") |> render_submit()
    assert Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false).priority == 52

    _ = render(view)
    refute_push_event(view, "pipeline_text:set", %{}, 300)
  end

  test "another page's change to the draft replaces the text", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = text_layout(conn, pipeline)

    # The same pipeline on a second page, in Parallel: a field changed there.
    {:ok, other, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")

    other
    |> form("#pipeline-editor-form", %{"pipeline" => %{"description" => "from the cards"}})
    |> render_change()

    _ = render(view)
    assert_push_event(view, "pipeline_text:set", %{text: text}, 1_000)
    assert text =~ "description: from the cards"
  end

  test "the editor asks once for what completion and hover offer", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = text_layout(conn, pipeline)

    view
    |> element("#pipeline-text")
    |> render_hook("pipeline_text_open", %{})

    assert_push_event(view, "pipeline_text:schema", %{id: "pipeline-text", schema: schema})

    # The pipeline's own fields, described by its attributes or here.
    assert %{key: "over_limit", values: ["refuse", "bypass", "warn"], description: over_limit} =
             Enum.find(schema.fields, &(&1.key == "over_limit"))

    assert over_limit =~ "body"
    assert Enum.find(schema.fields, &(&1.key == "name")).description =~ "name"

    # A node's keys, a container's, and the plugins with their settings.
    assert Enum.find(schema.node, &(&1.key == "type")).values ==
             ~w(choice try around for_each async continue upstream)

    assert Enum.any?(schema.containers["choice"], &(&1.key == "branches"))

    assert Enum.find(schema.containers["around"], &(&1.key == "plugin")).values ==
             ~w(response_cache throttle circuit_breaker)

    assert Enum.any?(schema.around["throttle"], &(&1.key == "max_concurrent"))
    assert Enum.any?(schema.around["circuit_breaker"], &(&1.key == "open_ms"))
    assert Enum.any?(schema.error_types, &(&1.type == "circuit_open"))
    script = Enum.find(schema.plugins, &(&1.id == "script"))
    assert Enum.any?(script.settings, &(&1.key == "source"))
    assert Enum.any?(schema.error_types, &(&1.type == "timeout"))
    assert Enum.any?(schema.conditions, &(&1.type == "method"))
  end

  test "History in Text compares as text, with no diagram to switch to", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    pipeline
    |> Ash.Changeset.for_update(:update, %{priority: 60})
    |> Ash.update!(authorize?: false, tenant: tenant.id)

    view = text_layout(conn, pipeline)
    view |> element("#pipeline-flow-mode-history") |> render_click()
    assert has_element?(view, "#pipeline-flow-history-list")

    for revision <- [1, 2] do
      view |> element("#pipeline-flow-history-compare-#{revision}") |> render_click()
    end

    assert has_element?(view, ".alternera-flow-parallel #pipeline-flow-history-text-diff")
    assert has_element?(view, "#pipeline-flow-history-text-diff [data-diff-line='added']", "60")
    refute has_element?(view, "#pipeline-flow-history-text")
  end

  test "a new pipeline and an earlier revision offer no Text", %{
    conn: conn,
    pipeline: pipeline,
    tenant: tenant
  } do
    pipeline
    |> Ash.Changeset.for_update(:update, %{priority: 60})
    |> Ash.update!(authorize?: false, tenant: tenant.id)

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?revision=1")
    refute has_element?(view, "#pipeline-flow-layout-text")
  end
end
