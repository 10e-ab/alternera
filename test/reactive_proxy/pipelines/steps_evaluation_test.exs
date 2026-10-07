defmodule ReactiveProxy.Pipelines.StepsEvaluationTest do
  @moduledoc """
  A pipeline's On request steps run where a rule's transformations and
  overrides used to: on the matched request, in section order, with the
  chain (`continue`) unchanged; its On response steps run in the response
  phase. Compiled and interpreted evaluation agree on the transformed
  request, the applied pipelines and the directives.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.Pipelines.Runner

  @tenant "00000000-0000-0000-0000-000000000000"

  setup do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    :ok
  end

  defp pipeline(attrs) do
    Map.merge(
      %{
        "id" => Ecto.UUID.generate(),
        "name" => "p-#{System.unique_integer([:positive])}",
        "enabled" => true,
        "priority" => 100,
        "continue" => false,
        "host_pattern" => "*",
        "conditions" => [],
        "on_request" => [],
        "on_response" => []
      },
      attrs
    )
  end

  defp as_struct(p) do
    %{
      id: p["id"],
      name: p["name"],
      priority: p["priority"],
      continue: p["continue"],
      host_pattern: p["host_pattern"],
      conditions: p["conditions"],
      on_request: p["on_request"],
      on_response: p["on_response"]
    }
  end

  # The section decides the direction: the same step sets a request header
  # in `on_request` and a response header in `on_response`.
  defp set_header(name, value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp config(settings), do: %{"plugin" => "configuration", "settings" => settings}

  defp request do
    %{
      method: "GET",
      host: "api.example.com",
      path: "/v1",
      url: "http://api.example.com/v1",
      headers: %{"Accept" => "*/*"},
      query_string: ""
    }
  end

  defp interpreted(pipelines, request) do
    {:ok, tracked, applied} =
      Pipelines.Evaluator.evaluate(request, @tenant, Enum.map(pipelines, &as_struct/1),
        compiled_version_override: 0
      )

    {tracked, applied}
  end

  defp compiled(pipelines, request) do
    {:ok, result} =
      Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), pipelines, version: 1)

    case result.module_name.evaluate_cascade(request) do
      nil -> {request, []}
      {transformed, matched} -> {transformed, matched}
    end
  end

  defp ids(applied), do: Enum.map(applied, &(Map.get(&1, :id) || Map.get(&1, :pipeline_id)))

  test "a Transform and a Configuration step both apply, compiled and interpreted alike" do
    p =
      pipeline(%{
        "on_request" => [set_header("X-Env", "staging"), config(%{"timeout_ms" => 30_000})]
      })

    {tracked, applied} = interpreted([p], request())
    {compiled_request, compiled_applied} = compiled([p], request())

    assert tracked.headers["X-Env"] == "staging"
    assert compiled_request.headers["X-Env"] == "staging"
    assert ids(applied) == [p["id"]]
    assert ids(compiled_applied) == [p["id"]]
    assert tracked.directives == %{timeout_ms: 30_000}
  end

  test "continue off ends evaluation at the first match" do
    first = pipeline(%{"priority" => 10, "on_request" => [set_header("X-A", "1")]})
    second = pipeline(%{"priority" => 20, "on_request" => [set_header("X-B", "2")]})

    for {req, applied} <- [
          interpreted([first, second], request()),
          compiled([first, second], request())
        ] do
      assert ids(applied) == [first["id"]]
      assert req.headers["X-A"] == "1"
      refute Map.has_key?(req.headers, "X-B")
    end
  end

  test "continue on matches the next pipeline against the changed request" do
    first =
      pipeline(%{"priority" => 10, "continue" => true, "on_request" => [set_header("X-A", "1")]})

    second =
      pipeline(%{
        "priority" => 20,
        "conditions" => [
          %{"type" => "headers", "field" => "X-A", "operator" => "equals", "value" => "1"}
        ],
        "on_request" => [set_header("X-B", "2")]
      })

    for {req, applied} <- [
          interpreted([first, second], request()),
          compiled([first, second], request())
        ] do
      assert ids(applied) == [first["id"], second["id"]]
      assert req.headers["X-B"] == "2"
    end
  end

  test "a pipeline with no steps still matches and still ends evaluation" do
    empty = pipeline(%{"priority" => 10})
    later = pipeline(%{"priority" => 20, "on_request" => [set_header("X-B", "2")]})

    for {req, applied} <- [
          interpreted([empty, later], request()),
          compiled([empty, later], request())
        ] do
      assert ids(applied) == [empty["id"]]
      refute Map.has_key?(req.headers, "X-B")
    end
  end

  test "the applied pipelines carry prepared steps the response phase runs, in order" do
    first =
      pipeline(%{
        "priority" => 10,
        "continue" => true,
        "on_response" => [set_header("X-R", "1")]
      })

    second = pipeline(%{"priority" => 20, "on_response" => [set_header("X-R", "2")]})

    for {_req, applied} <- [
          interpreted([first, second], request()),
          compiled([first, second], request())
        ] do
      %Runner.Result{status: :cont, message: response, outcomes: [[first_o], [second_o]]} =
        Runner.run_response(applied, %{status: 200, headers: %{}})

      assert response.headers["X-R"] == "2"
      assert %{path: "on_response/0", outcome: :applied} = first_o
      assert %{path: "on_response/0", outcome: :applied} = second_o
    end
  end

  test "directives merge earliest first across matched pipelines" do
    first =
      pipeline(%{
        "priority" => 10,
        "continue" => true,
        "on_request" => [config(%{"timeout_ms" => 2000})]
      })

    second =
      pipeline(%{
        "priority" => 20,
        "on_request" => [config(%{"timeout_ms" => 9000, "retry_policy" => "safe"})]
      })

    {tracked, _applied} = interpreted([first, second], request())
    assert tracked.directives == %{timeout_ms: 2000, retry_policy: :safe}
  end

  test "without the licence a Configuration step gives no directives; Transform still applies" do
    Licensing.put_test_override(:features, %{configuration_plugin: false})
    p = pipeline(%{"on_request" => [config(%{"timeout_ms" => 2000}), set_header("X-A", "1")]})

    {tracked, _applied} = interpreted([p], request())
    assert tracked.directives == %{}
    assert tracked.headers["X-A"] == "1"
  end
end
