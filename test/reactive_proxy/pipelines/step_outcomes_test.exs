defmodule ReactiveProxy.Pipelines.StepOutcomesTest do
  @moduledoc """
  The response head runs after `Pipelines.Engine` built each applied
  pipeline's execution data. `StepOutcomes.record/3` folds the response
  outcomes into the step they belong to, and a failed response step marks
  the execution as failed, unless the request phase already did.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.StepOutcomes

  defp pipeline(id, steps, success \\ true, error \\ nil) do
    %{
      id: id,
      execution_data: %{
        summary: %{steps: steps},
        success: success,
        error_message: error
      }
    }
  end

  defp request_step(plugin), do: %{plugin: plugin, outcome: :applied, summary: %{}}

  defp outcome(step, plugin, outcome, error \\ nil),
    do: %{step: step, plugin: plugin, outcome: outcome, summary: %{}, error: error}

  test "puts each outcome on the step at its position" do
    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [request_step("configuration"), request_step("transform")])],
        :response,
        %{"p" => [outcome(1, "transform", :applied)]}
      )

    [first, second] = recorded.execution_data.summary.steps
    refute Map.has_key?(first, :response)
    assert second.response == %{outcome: :applied, summary: %{}}
    assert recorded.execution_data.success
  end

  test "a failed response step fails the execution with its error" do
    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [request_step("transform")])],
        :response,
        %{"p" => [outcome(0, "transform", :failed, "boom")]}
      )

    assert %{success: false, error_message: "step transform (response): boom"} =
             recorded.execution_data

    assert [%{response: %{outcome: :failed, error: "boom"}}] =
             recorded.execution_data.summary.steps
  end

  test "an earlier request-phase failure keeps its message" do
    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [request_step("transform")], false, "step transform: first")],
        :response,
        %{"p" => [outcome(0, "transform", :failed, "second")]}
      )

    assert recorded.execution_data.error_message == "step transform: first"
  end

  test "pipelines are found by id or by the compiled payload's pipeline_id" do
    compiled =
      %{pipeline("c", [request_step("transform")]) | id: nil} |> Map.put(:pipeline_id, "c")

    [recorded] =
      StepOutcomes.record([compiled], :response, %{"c" => [outcome(0, "transform", :applied)]})

    assert [%{response: %{outcome: :applied}}] = recorded.execution_data.summary.steps
  end

  test "pipelines without outcomes or without execution data are left alone" do
    untouched = pipeline("other", [request_step("transform")])
    no_data = %{id: "p", steps: []}

    assert [^untouched, ^no_data] =
             StepOutcomes.record(
               [untouched, no_data],
               :response,
               %{"p" => [outcome(0, "transform", :applied)]}
             )

    assert StepOutcomes.record([untouched], :response, %{}) == [untouched]
  end
end
