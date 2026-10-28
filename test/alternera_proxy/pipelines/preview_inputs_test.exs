defmodule AlterneraProxy.Pipelines.PreviewInputsTest do
  @moduledoc """
  `PreviewInputs` on a cascade's recorded executions. A pipeline's
  variables are its own (spec 063 S3, E9): no other pipeline's are
  inputs. The values the pipelines inside a wrapper write to its inner
  parameters are (`PreviewInputsWrapperParametersTest`).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.PreviewInputs

  defp execution(pipeline_id, order, steps, priority) do
    %{
      pipeline_id: pipeline_id,
      pipeline: %{priority: priority},
      summary: %{"pipeline_order" => order, "steps" => steps}
    }
  end

  defp step(path, vars, extra \\ %{}),
    do: Map.merge(%{"path" => path, "outcome" => "applied", "vars" => vars}, extra)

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

  test "no other pipeline's variables are inputs, outer or inner (E9)" do
    inputs = PreviewInputs.of_executions(cascade(), "own", 50)

    assert inputs.ran?
    assert inputs.start == []
    assert inputs.inner == []
  end

  test "a pipeline that did not run on the exchange gets none either" do
    [outer, _own, inner] = cascade()

    inputs = PreviewInputs.of_executions([inner, outer], "absent", 50)

    refute inputs.ran?
    assert inputs.start == []
    assert inputs.inner == []
  end

  test "no executions, no inputs" do
    assert PreviewInputs.of_executions([], "own", 1) == %{
             start: [],
             inner: [],
             final: [],
             outer: [],
             outer_vars: %{},
             way_in: [],
             marks: %{},
             ran?: false
           }
  end

  test "outer_vars holds each outer pipeline's own variables as its request side left them" do
    inputs = PreviewInputs.of_executions(cascade(), "own", 50)

    # The last request-side snapshot: not the After's `late`, and not the
    # pipeline inside this one.
    assert inputs.outer_vars == %{"outer" => %{"request_id" => "r-1", "timestamp" => "t"}}
  end

  test "with_states/2 leaves a cut outer variable out of outer_vars" do
    inputs = %{
      start: [],
      inner: [],
      outer_vars: %{"outer" => %{"ok" => 1, "big" => %{"$cut" => true, "bytes" => 9}}},
      ran?: true
    }

    assert PreviewInputs.with_states(inputs, nil).outer_vars == %{"outer" => %{"ok" => 1}}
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
