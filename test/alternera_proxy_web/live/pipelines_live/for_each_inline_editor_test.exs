defmodule AlterneraProxyWeb.PipelinesLive.ForEachInlineEditorTest do
  @moduledoc """
  The For each's editor (`Plugins.CallEditor`): Pipeline or Inline steps,
  free input rows, the save of the steps it holds, and Make it a pipeline.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.PathLabel
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Private

  @card "pipeline-step-before-0"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "For each #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "for_each_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, before) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Loop #{System.unique_integer([:positive])}",
        host_pattern: "loop.example.com",
        priority: 50,
        before: before,
        implementation: [%{"id" => "next", "type" => "continue"}],
        after: []
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  defp save(view, pipeline) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => pipeline.name,
        "host_pattern" => pipeline.host_pattern,
        "priority" => "50"
      }
    })
    |> render_submit()
  end

  defp inline_loop do
    %{
      "id" => "loop",
      "type" => "for_each",
      "settings" => %{
        "each" => %{"in" => "request_body", "path" => "$.items"},
        "targets" => []
      },
      "steps" => [%{"id" => "done", "plugin" => "return", "settings" => %{"value" => "x"}}]
    }
  end

  defp open(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")
    view
  end

  test "opening and saving keeps the steps", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [inline_loop()])
    view = open(conn, pipeline)

    assert has_element?(view, "##{@card}-mode-inline[aria-checked=true]")
    save(view, pipeline)

    assert [%{"type" => "for_each", "settings" => settings, "steps" => [%{"id" => "done"}]}] =
             stored(pipeline, tenant).before

    refute Map.has_key?(settings, "inline")
  end

  test "the mode switches and a Pipeline step has no steps once saved, the switch back keeps them",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [inline_loop()])
    view = open(conn, pipeline)

    view |> element("##{@card}-mode-pipeline") |> render_click()
    assert has_element?(view, "##{@card}-mode-pipeline[aria-checked=true]")

    view |> element("##{@card}-mode-inline") |> render_click()
    assert has_element?(view, "##{@card}-mode-inline[aria-checked=true]")

    save(view, pipeline)
    assert [%{"steps" => [%{"id" => "done"}]}] = stored(pipeline, tenant).before
  end

  test "a free row takes a name and a variable or a template, and saves",
       %{conn: conn, tenant: tenant} do
    writer = %{
      "id" => "region",
      "plugin" => "transform",
      "settings" => %{
        "source" => %{"in" => "query", "name" => "region"},
        "target" => %{"in" => "vars", "name" => "region"}
      }
    }

    pipeline = create_pipeline(tenant, [writer, inline_loop()])
    view = open(conn, pipeline)
    card = "pipeline-step-before-1"

    view |> element("##{card}-input-add") |> render_click()
    view |> element("##{card}-input-add") |> render_click()

    type = fn id, value ->
      view |> element("##{id}") |> render_change(%{"_target" => [id], id => value})
    end

    type.("#{card}-row-0-name", "region")
    type.("#{card}-row-0-loc-source-in", "vars")
    type.("#{card}-row-0-loc-source-address", "region")

    type.("#{card}-row-1-name", "label")
    type.("#{card}-row-1-loc-source-in", "value")
    type.("#{card}-row-1-loc-source-address", "${input.item}")

    save(view, pipeline)

    assert [_writer, %{"settings" => %{"inputs" => rows}, "steps" => [%{"id" => "done"}]}] =
             stored(pipeline, tenant).before

    assert [
             %{"name" => "region", "from" => %{"in" => "vars", "name" => "region"}},
             %{"name" => "label", "value" => "${input.item}"}
           ] = rows

    refute Map.has_key?(List.last(rows), "from")

    view |> element("##{card}-row-1-remove") |> render_click()
    refute has_element?(view, "##{card}-row-1-name")
  end

  test "a reserved name says so", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [inline_loop()])
    view = open(conn, pipeline)

    view |> element("##{@card}-input-add") |> render_click()
    name = "#{@card}-row-0-name"
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => "item"})

    assert has_element?(view, "##{@card}-row-0-reserved")
  end

  test "a refused input row shows at the row, not in the step's error box",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [inline_loop()])
    view = open(conn, pipeline)

    view |> element("##{@card}-input-add") |> render_click()
    view |> element("##{@card}-input-add") |> render_click()

    type = fn id, value ->
      view |> element("##{id}") |> render_change(%{"_target" => [id], id => value})
    end

    type.("#{@card}-row-0-name", "region")
    type.("#{@card}-row-0-loc-source-in", "value")
    type.("#{@card}-row-0-loc-source-address", "eu")
    type.("#{@card}-row-1-name", "region")
    type.("#{@card}-row-1-loc-source-in", "value")
    type.("#{@card}-row-1-loc-source-address", "us")

    save(view, pipeline)

    # `For each: input 2: region is passed twice`, under the second row's
    # name, which it is about, and not under its source.
    assert has_element?(view, "##{@card}-row-1-name-error", "This input is passed twice")
    assert has_element?(view, "##{@card}-row-1-name.alternera-input-error[aria-invalid='true']")
    refute has_element?(view, "##{@card}-row-1-loc-source-error")
    refute has_element?(view, "##{@card}-row-0-name-error")
    refute has_element?(view, "##{@card}-errors", "input 2")
    assert [%{"settings" => settings}] = stored(pipeline, tenant).before
    refute Map.has_key?(settings, "inputs")
  end

  test "a refusal of the Each location shows at the Each picker", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = create_pipeline(tenant, [inline_loop()])
    view = open(conn, pipeline)

    # A variable with no name, which the plugin refuses as
    # `For each: each: …`.
    id = "#{@card}-loc-source-in"
    view |> element("##{id}") |> render_change(%{"_target" => [id], id => "vars"})
    save(view, pipeline)

    assert has_element?(view, "##{@card}-loc-source-error")
    refute view |> element("##{@card}-loc-source-error") |> render() =~ "For each: each:"
    refute has_element?(view, "##{@card}-errors")
  end

  test "Inline and back to Pipeline keeps the chosen pipeline", %{conn: conn, tenant: tenant} do
    callee = create_pipeline(tenant, [])

    loop = %{
      "id" => "loop",
      "type" => "for_each",
      "settings" => %{
        "pipeline_id" => callee.id,
        "each" => %{"in" => "request_body", "path" => "$.items"},
        "targets" => []
      }
    }

    pipeline = create_pipeline(tenant, [loop])
    view = open(conn, pipeline)

    view |> element("##{@card}-mode-inline") |> render_click()
    view |> element("##{@card}-mode-pipeline") |> render_click()
    render(view)
    save(view, pipeline)

    callee_id = callee.id

    assert [%{"settings" => %{"pipeline_id" => ^callee_id} = settings}] =
             stored(pipeline, tenant).before

    refute Map.has_key?(settings, "inline")
  end

  test "Make it a pipeline moves the steps to a private pipeline and calls it",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [inline_loop()])
    view = open(conn, pipeline)

    view |> element("##{@card}-make-pipeline") |> render_click()
    render(view)
    save(view, pipeline)

    assert [%{"settings" => %{"pipeline_id" => id} = settings} = step] =
             stored(pipeline, tenant).before

    refute Map.has_key?(settings, "inline")
    refute Map.has_key?(step, "steps")

    made = Ash.get!(Pipeline, id, authorize?: false, tenant: tenant.id)
    assert made.private
    assert [%{"id" => "done"}] = made.implementation
    assert made.labels[PathLabel.key()] == Private.path_label()
    assert made.host_pattern == pipeline.host_pattern
  end
end
