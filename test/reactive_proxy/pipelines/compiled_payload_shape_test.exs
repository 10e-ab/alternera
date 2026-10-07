defmodule ReactiveProxy.Pipelines.CompiledPayloadShapeTest do
  @moduledoc """
  A compiled pipelines module returns each matched pipeline in the shape
  interpreted evaluation produces, which `Pipelines.Evaluator` passes
  through. A module compiled before that, still active until the tenant
  recompiles, returns `pipeline_id`/`pipeline_name`; the evaluator rebuilds
  that payload into the same shape.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.PipelineFactory
  alias ReactiveProxy.Pipelines

  @shape_keys [
    :body_conditions,
    :continue,
    :deadline_ms,
    :directives,
    :id,
    :name,
    :on_error,
    :on_request,
    :on_response,
    :priority,
    :result,
    :step_outcomes,
    :tenant_id
  ]

  setup do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    :ok
  end

  defp request do
    %{
      method: "GET",
      path: "/api/items",
      host: "shape.example.com",
      headers: %{"host" => "shape.example.com"},
      query_string: "",
      scheme: "http",
      port: 80
    }
  end

  defp stored_pipeline do
    %{
      "id" => Ecto.UUID.generate(),
      "name" => "shape",
      "enabled" => true,
      "priority" => 10,
      "continue" => false,
      "host_pattern" => "shape.example.com",
      "conditions" => [%{"type" => "path", "operator" => "starts_with", "pattern" => "/api"}],
      "on_request" =>
        PipelineFactory.steps_from(%{
          request_transformations: [%{"type" => "headers", "add" => %{"X-Shape" => "1"}}],
          metadata: %{"timeout_ms" => 1_500}
        })
        |> PipelineFactory.sections_from()
        |> Map.fetch!(:on_request)
    }
  end

  test "a module compiled now returns the evaluator's shape, passed through as it is" do
    tenant = Ecto.UUID.generate()
    pipeline = stored_pipeline()
    {:ok, result} = Pipelines.Compiler.compile_pipelines(tenant, [pipeline], version: 1)

    {_request, [matched]} = result.module_name.evaluate_cascade(request())

    assert matched |> Map.keys() |> Enum.sort() == @shape_keys
    assert matched.id == pipeline["id"]
    assert matched.name == "shape"
    assert matched.directives == %{timeout_ms: 1_500}

    {:ok, tracked, [applied]} =
      Pipelines.Evaluator.evaluate(request(), tenant, nil, compiled_version_override: 1)

    assert tracked.pipeline_evaluation_mode == :compiled
    assert tracked.headers["X-Shape"] == "1"
    assert tracked.directives == %{timeout_ms: 1_500}
    assert applied |> Map.drop([:execution_data]) == matched
  end

  test "a module compiled before the change still evaluates: its payload is rebuilt" do
    tenant = Ecto.UUID.generate()
    pipeline = stored_pipeline()
    module = Pipelines.Compiler.module_name_for_tenant(tenant, 3)
    # Sections prepared before a Rewrite step's opts carried `:prepared`.
    sections =
      pipeline
      |> Pipelines.Runner.prepare(%{tenant_id: tenant})
      |> Map.update!(:on_request, fn steps ->
        Enum.map(steps, fn step -> Map.update!(step, :opts, &Map.delete(&1, :prepared)) end)
      end)

    # The payload as the compiler used to emit it (`pipeline_id`,
    # `pipeline_name`, no `id`, `result` or `deadline_ms`), after the old
    # cascade merged in what the steps returned.
    old_payload =
      Map.merge(sections, %{
        pipeline_id: pipeline["id"],
        pipeline_name: "shape",
        tenant_id: tenant,
        priority: 10,
        continue: false,
        body_conditions: false
      })

    Module.create(
      module,
      quote do
        def record_execution?, do: true

        def evaluate_cascade(request) do
          payload = unquote(Macro.escape(old_payload))
          result = Pipelines.Runner.run_request(payload, request)

          {result.message,
           [Map.merge(payload, %{directives: result.directives, step_outcomes: result.outcomes})]}
        end
      end,
      Macro.Env.location(__ENV__)
    )

    {:ok, tracked, [applied]} =
      Pipelines.Evaluator.evaluate(request(), tenant, nil, compiled_version_override: 3)

    assert tracked.pipeline_evaluation_mode == :compiled
    assert tracked.headers["X-Shape"] == "1"
    assert tracked.directives == %{timeout_ms: 1_500}

    assert applied |> Map.keys() |> Enum.sort() == @shape_keys
    assert applied.id == pipeline["id"]
    assert applied.name == "shape"
    assert applied.directives == %{timeout_ms: 1_500}

    assert [
             %{path: "on_request/0", outcome: :applied},
             %{path: "on_request/1", outcome: :applied}
           ] = applied.step_outcomes
  end
end
