defmodule ReactiveProxy.Pipelines.StepOutcomesTest do
  @moduledoc """
  The response head and the bodies run after `Pipelines.Engine` built each
  applied pipeline's execution data. `StepOutcomes.record/3` folds a later
  phase's outcomes into the entry of the node they belong to (by `path`),
  appends the nodes the request phase never visited (an On response
  step), and a failed step marks the execution as failed, unless the
  request phase already did.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.StepOutcomes

  defp pipeline(id, steps, success \\ true, error \\ nil) do
    %{
      id: id,
      execution_data: %{
        summary: %{format: 2, steps: steps},
        success: success,
        error_message: error
      }
    }
  end

  # An entry the request phase recorded for the step at `on_request/<index>`.
  defp request_step(index, plugin),
    do: %{
      path: "on_request/#{index}",
      section: :on_request,
      plugin: plugin,
      outcome: :applied,
      summary: %{}
    }

  defp outcome(path, plugin, outcome, error \\ nil),
    do: %{path: path, plugin: plugin, outcome: outcome, summary: %{}, error: error}

  test "puts each outcome on the entry with its path" do
    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [request_step(0, "configuration"), request_step(1, "transform")])],
        :request_body,
        %{"p" => [outcome("on_request/1", "transform", :applied)]}
      )

    [first, second] = recorded.execution_data.summary.steps
    refute Map.has_key?(first, :request_body)
    assert second.request_body == %{outcome: :applied, summary: %{}}
    assert recorded.execution_data.success
  end

  test "a node the request phase did not visit gets an entry of its own" do
    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [request_step(0, "configuration")])],
        :response,
        %{"p" => [Map.put(outcome("on_response/0", "transform", :applied), :id, "t1")]}
      )

    assert [
             %{path: "on_request/0"},
             %{path: "on_response/0", id: "t1", plugin: "transform", outcome: :applied}
           ] = recorded.execution_data.summary.steps
  end

  test "a failed step fails the execution with its error" do
    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [request_step(0, "transform")])],
        :request_body,
        %{"p" => [outcome("on_request/0", "transform", :failed, "boom")]}
      )

    assert %{success: false, error_message: "step transform (request_body): boom"} =
             recorded.execution_data

    assert [%{request_body: %{outcome: :failed, error: "boom"}}] =
             recorded.execution_data.summary.steps
  end

  test "a failed step with an id names it in the error" do
    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [request_step(0, "configuration")])],
        :response,
        %{
          "p" => [
            Map.put(outcome("on_response/0", "transform", :failed, "boom"), :id, "transform-1")
          ]
        }
      )

    assert recorded.execution_data.error_message ==
             "step transform-1 (transform, response): boom"
  end

  test "an earlier request-phase failure keeps its message" do
    [recorded] =
      StepOutcomes.record(
        [pipeline("p", [request_step(0, "transform")], false, "step transform: first")],
        :request_body,
        %{"p" => [outcome("on_request/0", "transform", :failed, "second")]}
      )

    assert recorded.execution_data.error_message == "step transform: first"
  end

  test "pipelines are found by id or by the compiled payload's pipeline_id" do
    compiled =
      %{pipeline("c", [request_step(0, "transform")]) | id: nil} |> Map.put(:pipeline_id, "c")

    [recorded] =
      StepOutcomes.record([compiled], :request_body, %{
        "c" => [outcome("on_request/0", "transform", :applied)]
      })

    assert [%{request_body: %{outcome: :applied}}] = recorded.execution_data.summary.steps
  end

  test "pipelines without outcomes or without execution data are left alone" do
    untouched = pipeline("other", [request_step(0, "transform")])
    no_data = %{id: "p", on_request: []}

    assert [^untouched, ^no_data] =
             StepOutcomes.record(
               [untouched, no_data],
               :response,
               %{"p" => [outcome("on_request/0", "transform", :applied)]}
             )

    assert StepOutcomes.record([untouched], :response, %{}) == [untouched]
  end

  test "summary/1 keeps the node's id, path, section and phase" do
    outcome = %{
      id: "s1",
      path: "on_request/0/branch:0/1",
      section: :on_request,
      phase: :request,
      plugin: "rewrite",
      outcome: :applied,
      summary: %{changed: true},
      error: nil
    }

    assert StepOutcomes.summary(outcome) == %{
             id: "s1",
             path: "on_request/0/branch:0/1",
             section: :on_request,
             phase: :request,
             plugin: "rewrite",
             outcome: :applied,
             summary: %{changed: true}
           }
  end
end
