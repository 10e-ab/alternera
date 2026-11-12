defmodule AlterneraProxy.Pipelines.CalledExecutionsTest do
  @moduledoc """
  A called pipeline gets an execution row of its own beside its caller's
  (`CalledExecutions.rows/1`): one per calling step, holding the call's
  steps, revision, outcome and inputs.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.CalledExecutions

  @caller "11111111-1111-1111-1111-111111111111"
  @callee "22222222-2222-2222-2222-222222222222"
  @deeper "33333333-3333-3333-3333-333333333333"

  defp row(steps) do
    %{
      id: @caller,
      execution_data: %{
        pipeline_id: @caller,
        pipeline_revision: 4,
        exchange_id: "e",
        summary: %{steps: steps, pipeline_order: 0, answered_by: nil},
        success: true,
        error_message: nil,
        conditions_matched: true
      }
    }
  end

  defp call(path, callee, steps, extra \\ %{}) do
    Map.merge(
      %{
        id: "call-#{path}",
        path: path,
        plugin: "call",
        outcome: "called",
        summary: %{pipeline_id: callee, pipeline_revision: 7},
        inputs: %{"item_number" => "42"},
        calls: steps
      },
      extra
    )
  end

  defp step(id, outcome \\ "applied"),
    do: %{id: id, path: "implementation/0", plugin: "respond", outcome: outcome}

  test "a pipeline with no calls gives no rows" do
    assert CalledExecutions.rows([row([step("a")])]) == []
  end

  test "a Call step gives its callee a row with the call's steps, revision and inputs" do
    assert [%{id: @callee, execution_data: data}] =
             CalledExecutions.rows([row([call("implementation/0", @callee, [step("answer")])])])

    assert data.pipeline_id == @callee
    assert data.pipeline_revision == 7
    assert data.exchange_id == "e"
    assert data.success
    assert [%{id: "answer"}] = data.summary.steps

    assert data.summary.called_by == %{
             pipeline_id: @caller,
             step_id: "call-implementation/0",
             path: "implementation/0",
             calls: 1,
             inputs: %{"item_number" => "42"}
           }
  end

  test "the request and context the call found go with it, from the calling step" do
    request = %{method: "GET", url: "https://h/a", headers: %{"x-tenant" => "t1"}}

    entry =
      call("implementation/0", @callee, [step("answer")], %{
        call_request: request,
        call_context: %{"customer" => "c1"}
      })

    assert [%{execution_data: %{summary: %{called_by: called_by}}}] =
             CalledExecutions.rows([row([entry])])

    assert called_by.request == request
    assert called_by.context == %{"customer" => "c1"}
  end

  test "a For each's request is its own step's, held once for its iterations" do
    iteration = %{
      id: "loop",
      path: "implementation/0",
      plugin: "for_each",
      outcome: "called",
      summary: %{pipeline_id: @callee, pipeline_revision: 7, item: 0},
      calls: [step("answer")]
    }

    loop = %{
      id: "loop",
      path: "implementation/0",
      plugin: "for_each",
      outcome: "applied",
      summary: %{pipeline_id: @callee, pipeline_revision: 7, items: 1, failed: 0},
      call_request: %{method: "POST", url: "https://h/", headers: %{}},
      calls: [iteration]
    }

    assert [%{execution_data: %{summary: %{called_by: called_by}}}] =
             CalledExecutions.rows([row([loop])])

    assert called_by.request.method == "POST"
    refute Map.has_key?(called_by, :context)
  end

  test "a failed call is a failed execution, saying which step" do
    entry = call("implementation/0", @callee, [step("boom", "failed") |> Map.put(:error, "bad")])

    assert [%{execution_data: data}] = CalledExecutions.rows([row([entry])])
    refute data.success
    assert data.error_message == "step boom: bad"
  end

  test "a failed step that recorded no error still says it failed" do
    assert [%{execution_data: data}] =
             CalledExecutions.rows([
               row([call("implementation/0", @callee, [step("boom", "failed")])])
             ])

    assert data.error_message == "step boom: failed"
  end

  test "a failure deeper down fails each row it bubbled up through" do
    # A callee's failure is its calling step's (`Runner`, FR-072): the
    # inner Call's entry carries the error, and so does the outer's.
    inner =
      call("before/0", @deeper, [step("boom", "failed") |> Map.put(:error, "bad")], %{
        error: "bad"
      })

    outer = call("implementation/0", @callee, [inner], %{error: "bad"})

    assert [%{execution_data: callee}, %{execution_data: deeper}] =
             CalledExecutions.rows([row([outer])])

    refute callee.success
    refute deeper.success
  end

  test "a called pipeline's own calls give rows too, under its calling step" do
    inner = call("before/0", @deeper, [step("deep")])
    outer = call("implementation/0", @callee, [inner])

    assert [%{id: @callee}, %{id: @deeper, execution_data: deeper}] =
             CalledExecutions.rows([row([outer])])

    assert deeper.summary.called_by.pipeline_id == @callee
    assert deeper.summary.called_by.path == "before/0"
  end

  test "a For each's calls give one row, holding the first that failed, with the count" do
    iteration = fn index, outcome ->
      %{
        id: "loop",
        path: "implementation/0",
        plugin: "for_each",
        outcome: "called",
        summary: %{pipeline_id: @callee, pipeline_revision: 7, item: index},
        inputs: %{"item" => index},
        calls: [step("answer-#{index}", outcome)]
      }
    end

    loop = %{
      id: "loop",
      path: "implementation/0",
      plugin: "for_each",
      outcome: "applied",
      summary: %{pipeline_id: @callee, pipeline_revision: 7, items: 3, failed: 1},
      calls: [iteration.(0, "applied"), iteration.(1, "failed"), iteration.(2, "applied")]
    }

    assert [%{id: @callee, execution_data: data}] = CalledExecutions.rows([row([loop])])
    assert data.summary.called_by.calls == 3
    assert data.summary.called_by.inputs == %{"item" => 1}
    assert [%{id: "answer-1"}] = data.summary.steps
    refute data.success
  end

  test "two Call steps of the same pipeline give a row each" do
    steps = [call("before/0", @callee, [step("a")]), call("after/0", @callee, [step("b")])]

    assert [%{execution_data: first}, %{execution_data: second}] =
             CalledExecutions.rows([row(steps)])

    assert first.summary.called_by.path == "before/0"
    assert second.summary.called_by.path == "after/0"
  end

  test "string keys, as read back from the database, are read alike" do
    entry = %{
      "id" => "c",
      "path" => "implementation/0",
      "plugin" => "call",
      "outcome" => "called",
      "summary" => %{"pipeline_id" => @callee, "pipeline_revision" => 3},
      "calls" => [%{"id" => "x", "outcome" => "applied"}]
    }

    assert [%{id: @callee, execution_data: %{pipeline_revision: 3}}] =
             CalledExecutions.rows([row([entry])])
  end
end
