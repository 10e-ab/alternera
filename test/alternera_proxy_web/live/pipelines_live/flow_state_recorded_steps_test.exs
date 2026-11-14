defmodule AlterneraProxyWeb.PipelinesLive.FlowStateRecordedStepsTest do
  @moduledoc """
  `FlowState.recorded_steps/1`: the steps the preview's exchange recorded
  for the pipeline drawn, from its own execution or, for a called pipeline,
  from under the call that ran it in another pipeline's execution: a Call
  step's, or one a Script's `pipeline.call` made.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.PipelinesLive.FlowState

  @line_steps [%{"id" => "company", "path" => "implementation/2", "plugin" => "request"}]

  defp state(pipeline_id, executions),
    do: %{preview: %{executions: executions}, pipeline: %{id: pipeline_id}}

  defp execution(pipeline_id, steps),
    do: %{pipeline_id: pipeline_id, summary: %{"steps" => steps}}

  # One call a Script made: under the script's own entry, outcome
  # `called`, the callee in its summary.
  defp script_calling(callee_id, callee_steps),
    do: %{
      "id" => "rows",
      "plugin" => "script",
      "outcome" => "applied",
      "calls" => [
        %{
          "id" => "rows",
          "plugin" => "script",
          "outcome" => "called",
          "summary" => %{"pipeline_id" => callee_id},
          "calls" => callee_steps
        }
      ]
    }

  test "a pipeline a Script called, under a Call, takes the steps recorded there" do
    caller =
      execution("caller", [
        %{
          "id" => "create-rows",
          "plugin" => "call",
          "outcome" => "called",
          "summary" => %{"pipeline_id" => "rows"},
          "calls" => [script_calling("line", @line_steps)]
        }
      ])

    assert FlowState.recorded_steps(state("line", [caller])) == @line_steps
    assert [%{"id" => "rows"}] = FlowState.recorded_steps(state("rows", [caller]))
    assert FlowState.recorded_steps(state("elsewhere", [caller])) == []
  end

  test "the script's own entry is not a call of the pipeline it lives in" do
    caller = execution("caller", [script_calling("line", @line_steps)])

    assert FlowState.recorded_steps(state("line", [caller])) == @line_steps
    assert FlowState.recorded_steps(state("rows", [caller])) == []
  end

  test "a callee's step that ran in a body phase carries that phase's outcome" do
    # The Call step's request phase visited the callee's Script and skipped
    # it; the request body phase ran it, recorded under `request_body`.
    greet = %{"id" => "greet", "path" => "implementation/0", "plugin" => "script"}

    caller =
      execution("caller", [
        %{
          "id" => "callit",
          "plugin" => "call",
          "outcome" => "skipped",
          "summary" => %{"pipeline_id" => "callee"},
          "calls" => [Map.put(greet, "outcome", "skipped")],
          "request_body" => %{
            "outcome" => "applied",
            "calls" => [Map.put(greet, "outcome", "applied")]
          }
        }
      ])

    assert [step] = FlowState.recorded_steps(state("callee", [caller]))
    assert step["outcome"] == "skipped"
    assert step["request_body"]["outcome"] == "applied"
  end
end
