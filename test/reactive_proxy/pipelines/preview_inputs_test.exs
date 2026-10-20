defmodule ReactiveProxy.Pipelines.PreviewInputsTest do
  @moduledoc """
  `PreviewInputs`: the variables the other pipelines of a cascade gave one
  pipeline, from the executions' recorded `vars`: what the outer ones'
  request side set before it began, and what the inner ones added or
  changed by the time the response came back through its Continue.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.PreviewInputs

  defp execution(pipeline_id, order, steps, priority) do
    %{
      pipeline_id: pipeline_id,
      pipeline: %{priority: priority},
      summary: %{"pipeline_order" => order, "steps" => steps}
    }
  end

  defp step(path, vars, extra \\ %{}),
    do: Map.merge(%{"path" => path, "outcome" => "applied", "vars" => vars}, extra)

  defp names(list), do: Map.new(list, &{&1.name, &1.value})

  # request context (outer) → health (the one previewed) → GET /health (inner)
  defp cascade do
    [
      execution(
        "outer",
        0,
        [
          step("before/0", %{"request_id" => "r-1"}),
          step("before/1", %{"request_id" => "r-1", "timestamp" => "t"}),
          %{"path" => "implementation/0", "outcome" => "applied"},
          step("after/0", %{"request_id" => "r-1", "timestamp" => "t", "late" => 1})
        ],
        10
      ),
      execution(
        "own",
        1,
        [
          step("before/0", %{"request_id" => "r-1", "timestamp" => "t", "path" => "/health"})
        ],
        50
      ),
      execution(
        "inner",
        2,
        [
          step("implementation/0", %{
            "request_id" => "r-1",
            "timestamp" => "t",
            "path" => "/health",
            "health" => [%{"name" => "Google API"}]
          })
        ],
        100
      )
    ]
  end

  test "start holds what the outer request side set; After steps of outer pipelines do not count" do
    inputs = PreviewInputs.of_executions(cascade(), "own", 50)

    assert inputs.ran?
    assert names(inputs.start) == %{"request_id" => "r-1", "timestamp" => "t"}
  end

  test "inner holds only what the inner pipelines added or changed, not the pipeline's own writes" do
    inputs = PreviewInputs.of_executions(cascade(), "own", 50)

    assert names(inputs.inner) == %{"health" => [%{"name" => "Google API"}]}
  end

  test "an inner After step's later record counts, the outermost After does not" do
    [outer, own, inner] = cascade()

    late = step("after/0", %{"request_id" => "r-1", "health" => "late"}, %{"side" => "response"})
    inner = update_in(inner, [:summary, "steps"], &(&1 ++ [late]))

    inputs = PreviewInputs.of_executions([outer, own, inner], "own", 50)
    assert names(inputs.inner) == %{"health" => "late"}
  end

  test "a pipeline that did not run on the exchange is placed by its priority" do
    [outer, _own, inner] = cascade()
    outer = %{outer | pipeline: %{priority: 10}}
    inner = %{inner | pipeline: %{priority: 100}}

    inputs = PreviewInputs.of_executions([inner, outer], "absent", 50)

    refute inputs.ran?
    assert names(inputs.start) == %{"request_id" => "r-1", "timestamp" => "t"}
    assert Map.has_key?(names(inputs.inner), "health")
  end

  test "a pipeline whose priority changed since is placed as it would run today" do
    # Recorded with the previewed pipeline innermost (it ran last); today
    # its priority puts it between the two.
    executions = [
      execution("outer", 0, [step("before/0", %{"request_id" => "r-1"})], 10),
      execution("inner", 1, [step("before/0", %{"request_id" => "r-1", "health" => "up"})], 100),
      execution(
        "own",
        2,
        [step("before/0", %{"request_id" => "r-1", "health" => "up", "path" => "/h"})],
        400
      )
    ]

    inputs = PreviewInputs.of_executions(executions, "own", 50)

    assert names(inputs.start) == %{"request_id" => "r-1"}
    assert names(inputs.inner) == %{"health" => "up"}
  end

  test "no executions, no inputs" do
    assert PreviewInputs.of_executions([], "own", 1) == %{
             start: [],
             inner: [],
             final: [],
             outer: [],
             way_in: [],
             marks: %{},
             ran?: false
           }
  end

  test "values/2 leaves out what the record cut or redacted and puts the edits over the rest" do
    inputs = %{
      start: [
        %{name: "a", value: 1, state: :ok},
        %{name: "big", value: %{"$cut" => true}, state: :cut},
        %{name: "secret", value: "[REDACTED]", state: :redacted}
      ],
      inner: [%{name: "health", value: [], state: :ok}],
      ran?: true
    }

    assert PreviewInputs.values(inputs, %{inner: %{"health" => [1]}}) ==
             %{start: %{"a" => 1}, inner: %{"health" => [1]}}
  end

  test "with_states/2 marks a value the record cut short" do
    inputs = %{
      start: [%{name: "big", value: %{"$cut" => true, "bytes" => 9, "head" => "x"}, state: :ok}],
      inner: [],
      ran?: true
    }

    assert [%{state: :cut}] = PreviewInputs.with_states(inputs, nil).start
  end

  test "an edited value reads back as a string when the recorded one was, else as JSON" do
    assert PreviewInputs.parse("[1]", "text") == {:ok, "[1]"}
    assert PreviewInputs.parse("[1]", []) == {:ok, [1]}
    assert PreviewInputs.parse("not json", []) == :error
    assert PreviewInputs.text(%{"a" => 1}) == ~s({"a":1})
    assert PreviewInputs.text("plain") == "plain"
  end
end
