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
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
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
    assert has_element?(view, "#pipeline-text[phx-hook='PipelineText']")
    assert has_element?(view, "[data-editor-column='preview']")
    # No cards: the text is the editor.
    refute has_element?(view, "[data-pipeline-step]")
    assert has_element?(view, ".ap-flow-viewport.hidden")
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

  test "the editor asks once for what completion and hover offer", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = text_layout(conn, pipeline)

    view
    |> element("#pipeline-text")
    |> render_hook("pipeline_text_schema", %{})

    assert_push_event(view, "pipeline_text:schema", %{id: "pipeline-text", schema: schema})

    # The pipeline's own fields, described by its attributes or here.
    assert %{key: "over_limit", values: ["refuse", "bypass"], description: over_limit} =
             Enum.find(schema.fields, &(&1.key == "over_limit"))

    assert over_limit =~ "body"
    assert Enum.find(schema.fields, &(&1.key == "name")).description =~ "name"

    # A node's keys, a container's, and the plugins with their settings.
    assert Enum.find(schema.node, &(&1.key == "type")).values == ~w(choice try cache)
    assert Enum.any?(schema.containers["choice"], &(&1.key == "branches"))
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

    assert has_element?(view, ".ap-flow-parallel #pipeline-flow-history-text-diff")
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

    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
    refute has_element?(view, "#pipeline-flow-layout-text")
  end
end
