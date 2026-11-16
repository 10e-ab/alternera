defmodule AlterneraProxyWeb.PipelinesLive.AsyncEditorTest do
  @moduledoc """
  The Async step's editor (`Plugins.CallEditor`, `plugin` `"async"`):
  Pipeline or Inline steps as For each has, its own fields (Run as, Run
  timeout, If no run slot is free, At most at once, Record runs), no To
  rows, its steps drawn and saved, and Make it a pipeline.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.PipelinesLive.EditorTree

  @card "pipeline-step-before-0"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Async #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "async_#{System.unique_integer([:positive])}@example.com",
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
        name: "Async #{System.unique_integer([:positive])}",
        host_pattern: "async.example.com",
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

  defp inline_async do
    %{
      "id" => "audit",
      "type" => "async",
      "settings" => %{"inputs" => [%{"name" => "order", "value" => "7"}]},
      "steps" => [%{"id" => "done", "plugin" => "return", "settings" => %{"value" => "x"}}]
    }
  end

  defp open(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")
    view
  end

  defp type(view, id, value),
    do: view |> element("##{id}") |> render_change(%{"_target" => [id], id => value})

  test "opens inline, draws its steps, has its own fields and no To rows, and saves them",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [inline_async()])
    view = open(conn, pipeline)

    assert has_element?(view, "##{@card}-mode-inline[aria-checked=true]")
    assert has_element?(view, "##{@card}-async")
    assert has_element?(view, "##{@card}-run")
    assert has_element?(view, "##{@card}-record-runs[aria-checked=true]")
    refute has_element?(view, "##{@card}-target-add")
    refute has_element?(view, "##{@card}-row-0-reserved")

    save(view, pipeline)

    assert [%{"type" => "async", "settings" => settings, "steps" => [%{"id" => "done"}]}] =
             stored(pipeline, tenant).before

    refute Map.has_key?(settings, "inline")
    assert settings["inputs"] == [%{"name" => "order", "value" => "7"}]
  end

  test "its fields store what differs from the default and nothing else",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [inline_async()])
    view = open(conn, pipeline)

    type(view, "#{@card}-run-timeout", "2500")
    type(view, "#{@card}-when-full", "skip")
    type(view, "#{@card}-max-parallel", "4")
    view |> element("##{@card}-record-runs") |> render_click()
    assert has_element?(view, "##{@card}-record-runs[aria-checked=false]")

    save(view, pipeline)

    assert [%{"settings" => settings}] = stored(pipeline, tenant).before

    assert %{
             "run_timeout_ms" => 2500,
             "when_full" => "skip",
             "max_parallel" => 4,
             "record_runs" => false
           } = settings

    type(view, "#{@card}-run-timeout", "10000")
    type(view, "#{@card}-when-full", "fail")
    type(view, "#{@card}-max-parallel", "")
    view |> element("##{@card}-record-runs") |> render_click()
    save(view, pipeline)

    assert [%{"settings" => settings}] = stored(pipeline, tenant).before

    refute Enum.any?(
             ~w(run_timeout_ms when_full max_parallel record_runs),
             &Map.has_key?(settings, &1)
           )
  end

  test "text that is no whole number is kept for the save to refuse, not dropped",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [inline_async()])
    view = open(conn, pipeline)

    type(view, "#{@card}-run-timeout", "1.5")
    html = save(view, pipeline)

    assert html =~ "run_timeout_ms is a whole number"
    assert [%{"settings" => settings}] = stored(pipeline, tenant).before
    refute Map.has_key?(settings, "run_timeout_ms")
  end

  test "Pipeline parks the steps and the switch back brings them again",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [inline_async()])
    view = open(conn, pipeline)

    view |> element("##{@card}-mode-pipeline") |> render_click()
    assert has_element?(view, "##{@card}-mode-pipeline[aria-checked=true]")
    refute has_element?(view, "##{@card}-async")
    assert has_element?(view, "##{@card}-pipeline")

    view |> element("##{@card}-mode-inline") |> render_click()
    assert has_element?(view, "##{@card}-async")

    save(view, pipeline)
    assert [%{"steps" => [%{"id" => "done"}]}] = stored(pipeline, tenant).before
  end

  test "Make it a pipeline moves the steps to a private pipeline the step starts",
       %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, [inline_async()])
    view = open(conn, pipeline)

    view |> element("##{@card}-make-pipeline") |> render_click()
    render(view)
    save(view, pipeline)

    assert [%{"type" => "async", "settings" => %{"pipeline_id" => id} = settings} = step] =
             stored(pipeline, tenant).before

    refute Map.has_key?(settings, "inline")
    refute Map.has_key?(step, "steps")

    made = Ash.get!(Pipeline, id, authorize?: false, tenant: tenant.id)
    assert made.private
    assert [%{"id" => "done"}] = made.implementation
  end

  describe "the editor tree" do
    test "the steps are the list <key>/async, and walk like a For each's" do
      tree =
        EditorTree.from_pipeline(%{
          before: [inline_async()],
          implementation: [],
          after: [],
          on_error: [],
          name: "Async",
          host_pattern: "async.example.com",
          priority: 100,
          enabled: true,
          conditions: []
        })

      [node] = tree["before"]
      assert EditorTree.inline_loop?(node)
      assert [{key, [%{step_id: "done"}]}] = EditorTree.child_lists(node)
      assert key == node.key <> "/async"
      assert key in EditorTree.list_keys(tree)
      assert EditorTree.in_scope?("before/0/async/0")
      refute EditorTree.in_scope?("before/0/asyncs")
    end
  end
end
