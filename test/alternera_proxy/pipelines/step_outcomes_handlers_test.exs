defmodule AlterneraProxy.Pipelines.StepOutcomesHandlersTest do
  @moduledoc """
  What an execution summary records about On error propagation (spec 056
  S1, data-model "pipeline_executions.summary"; research R7): every
  handler tried (`handlers`, in order), the one that answered
  (`handled_by`, nil when none did), the error's `cause`, and the step
  that produced a pivotless flow's response (`answered_by.step_id`).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner.Error
  alias AlterneraProxy.Pipelines.StepOutcomes

  defp pipeline(id),
    do: %{id: id, execution_data: %{success: true, error_message: nil, summary: %{steps: []}}}

  test "an answering handler after one that did not" do
    stop = %{
      status: :respond,
      answer: %{status: 503},
      error: Error.new("teapot", "boom", pipeline_id: "B", step_id: "bad"),
      pipeline_id: "B",
      step_id: "a",
      handled_by: "A",
      handlers: ["B", "A"]
    }

    [a, b] = StepOutcomes.record_stop([pipeline("A"), pipeline("B")], stop)

    for p <- [a, b] do
      summary = p.execution_data.summary
      assert summary.handlers == ["B", "A"]
      assert summary.handled_by == "A"
      assert summary.answered_by == %{pipeline_id: "A", step_id: "a"}
    end
  end

  test "none answered: handled_by nil, handlers listed, the failing pipeline unsuccessful" do
    stop = %{
      status: :error,
      answer: nil,
      error: Error.new("teapot", "boom", pipeline_id: "B", step_id: "bad"),
      pipeline_id: "B",
      step_id: "bad",
      handled_by: nil,
      handlers: ["B", "A"]
    }

    [a, b] = StepOutcomes.record_stop([pipeline("A"), pipeline("B")], stop)

    assert b.execution_data.summary.handled_by == nil
    assert b.execution_data.summary.handlers == ["B", "A"]
    assert b.execution_data.success == false
    assert a.execution_data.success == true
  end

  test "the error's cause is recorded, nested one level" do
    cause = Error.new("teapot", "inner", pipeline_id: "C")
    error = %{Error.new("handler_broke", "outer", pipeline_id: "C") | cause: cause}

    stop = %{
      status: :error,
      answer: nil,
      error: error,
      pipeline_id: "C",
      step_id: "own",
      handled_by: nil,
      handlers: ["C"]
    }

    [c] = StepOutcomes.record_stop([pipeline("C")], stop)

    assert %{type: "handler_broke", cause: %{type: "teapot"}} = c.execution_data.summary.error
  end

  test "a pivotless flow's answer names its producing step" do
    stop = %{
      status: :respond,
      answer: %{status: 200},
      error: nil,
      pipeline_id: "C",
      step_id: "google",
      handled_by: nil,
      handlers: []
    }

    [c] = StepOutcomes.record_stop([pipeline("C")], stop)
    assert c.execution_data.summary.answered_by == %{pipeline_id: "C", step_id: "google"}
    assert c.execution_data.summary.handlers == []
  end

  test "a stop from before handlers existed records no handlers key" do
    stop = %{
      status: :respond,
      answer: %{status: 200},
      error: nil,
      pipeline_id: "C",
      step_id: "r",
      handled_by: nil
    }

    [c] = StepOutcomes.record_stop([pipeline("C")], stop)
    refute Map.has_key?(c.execution_data.summary, :handlers)
  end
end
