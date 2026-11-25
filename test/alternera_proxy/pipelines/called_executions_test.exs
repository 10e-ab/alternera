defmodule AlterneraProxy.Pipelines.CalledExecutionsTest do
  @moduledoc """
  A called pipeline gets an execution row of its own beside its caller's
  (`CalledExecutions.rows/1`): one per calling step, holding the call's
  steps, revision, outcome and inputs.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.CalledExecutions
  alias AlterneraProxy.Pipelines.CallHarness
  alias AlterneraProxy.Pipelines.Engine
  alias AlterneraProxy.Pipelines.PipelineExecution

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

  describe "a call's later phases" do
    # As `StepOutcomes` records them: the calling step's entry gains a key
    # per phase, whose `calls` are the callee's steps in that phase.
    defp body_phase(calls, extra \\ %{}) do
      Map.merge(
        %{
          outcome: "called",
          phase: "request_body",
          summary: %{pipeline_id: @callee, pipeline_revision: 7},
          calls: calls
        },
        extra
      )
    end

    defp greet(outcome, extra \\ %{}),
      do:
        Map.merge(
          %{
            id: "greet",
            path: "implementation/0",
            section: "flow",
            plugin: "script",
            outcome: outcome
          },
          extra
        )

    test "a step that ran in the body phase is recorded there, not only as skipped" do
      entry =
        call("implementation/0", @callee, [greet("skipped")], %{
          request_body: body_phase([greet("applied", %{phase: "request_body", time_us: 155})])
        })

      assert [%{id: @callee, execution_data: data}] = CalledExecutions.rows([row([entry])])
      assert data.success

      assert [%{id: "greet", outcome: "skipped", request_body: body}] = data.summary.steps
      assert body.outcome == "applied"
      assert body.time_us == 155
      refute Map.has_key?(body, :id)
    end

    test "a step the request phase never visited is added" do
      entry =
        call("implementation/0", @callee, [], %{
          request_body: body_phase([greet("applied", %{phase: "request_body"})])
        })

      assert [%{execution_data: data}] = CalledExecutions.rows([row([entry])])
      assert [%{id: "greet", outcome: "applied"}] = data.summary.steps
    end

    test "a failure in the body phase fails the row" do
      entry =
        call("implementation/0", @callee, [greet("skipped")], %{
          request_body: body_phase([greet("failed", %{error: "boom"})])
        })

      assert [%{execution_data: data}] = CalledExecutions.rows([row([entry])])
      refute data.success
      assert data.error_message == "step greet: boom"
    end

    test "string keys, as a row read back from the database has them" do
      entry = %{
        "id" => "callit",
        "path" => "implementation/0",
        "plugin" => "call",
        "outcome" => "called",
        "summary" => %{"pipeline_id" => @callee},
        "calls" => [%{"id" => "greet", "path" => "implementation/0", "outcome" => "skipped"}],
        "request_body" => %{
          "outcome" => "called",
          "calls" => [%{"id" => "greet", "path" => "implementation/0", "outcome" => "applied"}]
        }
      }

      assert [%{execution_data: data}] = CalledExecutions.rows([row([entry])])

      assert [%{"outcome" => "skipped", "request_body" => %{"outcome" => "applied"}}] =
               data.summary.steps
    end
  end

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

  # An inline For each's iterations name the holding pipeline (its steps
  # are that pipeline's, prepared as a callee: `Runner.Prepare`), marked
  # `inline`: no call of it, so no second row of the caller; a Call in the
  # steps is a call like any, under its own step.
  test "an inline For each gives no row of its own pipeline, its steps' calls do" do
    inline = %{pipeline_id: @caller, pipeline_revision: nil, inline: true}

    iteration = fn index ->
      %{
        id: "loop",
        path: "implementation/0",
        plugin: "for_each",
        outcome: "called",
        summary: Map.put(inline, :item, index),
        inputs: %{"item" => index},
        calls: [
          call("implementation/0/each/0", @callee, [step("answer")]),
          step("note")
        ]
      }
    end

    loop = %{
      id: "loop",
      path: "implementation/0",
      plugin: "for_each",
      outcome: "called",
      summary: Map.merge(inline, %{items: 2, failed: 0}),
      calls: [iteration.(0), iteration.(1)]
    }

    assert [%{id: @callee, execution_data: data}] = CalledExecutions.rows([row([loop])])
    assert data.summary.called_by.pipeline_id == @caller
    assert data.summary.called_by.path == "implementation/0/each/0"
    assert data.summary.called_by.calls == 2
  end

  test "a pipeline calling itself still gets a row of the call" do
    entry = call("implementation/0", @caller, [step("answer")])

    assert [%{id: @caller, execution_data: data}] = CalledExecutions.rows([row([entry])])
    assert data.summary.called_by.pipeline_id == @caller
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

  describe "a consumed message's run" do
    @consumed %{message_id: "m-1", receive_count: 2}

    test "marks the harness's call, not the pipelines that call in turn" do
      harness_call =
        call("implementation/0", @caller, [call("implementation/0", @deeper, [step("x")])], %{
          id: CallHarness.step_id()
        })

      harness =
        [harness_call]
        |> row()
        |> put_in([:execution_data, :summary, :consumed], @consumed)

      assert [%{id: @caller, execution_data: run}, %{id: @deeper, execution_data: deeper}] =
               CalledExecutions.rows([harness])

      assert run.summary.consumed == @consumed
      assert PipelineExecution.consumed(run) == @consumed
      refute Map.has_key?(deeper.summary, :consumed)
      assert PipelineExecution.consumed(deeper) == nil
    end

    test "leaves out a call by a step of the harness's id in the called pipeline" do
      inner = call("implementation/0", @deeper, [step("x")], %{id: CallHarness.step_id()})

      harness_call =
        call("implementation/0", @caller, [inner], %{id: CallHarness.step_id()})

      harness =
        [harness_call]
        |> row()
        |> put_in([:execution_data, :summary, :consumed], @consumed)

      assert [%{id: @caller, execution_data: run}, %{id: @deeper, execution_data: deeper}] =
               CalledExecutions.rows([harness])

      assert PipelineExecution.consumed(run) == @consumed
      assert PipelineExecution.consumed(deeper) == nil
      assert deeper.summary.called_by.step_id == CallHarness.step_id()
    end
  end

  describe "a trigger's run" do
    # The run's harness (`CallHarness.trigger_caller/3`): a caller of one
    # Call step whose callee is the pipeline, and the Respond that answers
    # with its result, marked `harness_run?` and carrying, for a message,
    # `consumed`.
    defp trigger_harness(calls) do
      calls
      |> row()
      |> put_in([:execution_data, :harness_run?], true)
      |> put_in([:execution_data, :summary, :consumed], %{message_id: "m-1", receive_count: 1})
      |> put_in([:execution_data, :summary, :answered_by], %{
        pipeline_id: @caller,
        step_id: CallHarness.step_id() <> "-answer"
      })
    end

    defp answer, do: step(CallHarness.step_id() <> "-answer")

    defp records(harness),
      do: Engine.build_execution_records([harness], Ecto.UUID.generate(), Ecto.UUID.generate())

    test "is one row, the pipeline's at the revision it ran, not the harness's and its call's" do
      harness_call =
        call("implementation/0", @caller, [step("answer")], %{id: CallHarness.step_id()})

      harness = trigger_harness([harness_call, answer()])
      assert CalledExecutions.harness_run?(harness)

      assert [%{pipeline_revision: 7, summary: summary, success: true}] = records(harness)
      assert [%{id: "answer"}] = summary.steps
      assert summary.consumed == %{message_id: "m-1", receive_count: 1}
      refute Map.has_key?(summary, :called_by)
      refute Map.has_key?(summary, :answered_by)
    end

    test "a failed run names the pipeline's step that failed" do
      failed = step("check", "failed") |> Map.put(:error, "refused")

      harness_call =
        call("implementation/0", @caller, [failed], %{
          id: CallHarness.step_id(),
          outcome: :failed,
          error: "refused"
        })

      harness =
        [harness_call]
        |> trigger_harness()
        |> put_in([:execution_data, :success], false)
        |> put_in([:execution_data, :summary, :error], %{
          type: "connection",
          message: "refused",
          step_id: CallHarness.step_id(),
          step: %{"id" => "check", "pipeline_id" => @caller}
        })

      assert [%{success: false, error_message: message, summary: summary}] = records(harness)
      assert summary.error.step_id == "check"
      assert message == "step check (connection): refused"
    end

    test "a run whose call failed before the pipeline's steps ran is the harness's row" do
      failed_call = %{
        id: CallHarness.step_id(),
        path: "implementation/0",
        plugin: "call",
        outcome: :failed,
        error: "input_error"
      }

      harness =
        [failed_call]
        |> trigger_harness()
        |> put_in([:execution_data, :success], false)

      assert [%{pipeline_revision: 4, success: false}] = records(harness)
    end

    test "a run whose pipeline's On error ran is one row holding the On error's steps" do
      failed = step("check", "failed") |> Map.put(:error, "refused")

      harness_call =
        call("implementation/0", @caller, [failed], %{
          id: CallHarness.step_id(),
          outcome: :failed,
          error: "refused"
        })

      for id <- ["apologise", CallHarness.step_id() <> "-answer"] do
        handled = %{
          id: id,
          path: "on_error/0",
          section: :on_error,
          plugin: "respond",
          outcome: "applied"
        }

        harness = trigger_harness([harness_call, handled, answer()])

        assert [%{pipeline_revision: 7, summary: summary}] = records(harness)
        assert Enum.map(summary.steps, & &1.id) == ["check", id]
      end
    end
  end

  describe "an inline Async scope's run" do
    @async_by %{pipeline_id: @caller, step_id: "audit", path: "before/0", exchange_id: "parent"}

    # The run's harness: a caller of one Call step (`CallHarness`) whose
    # callee is the holding pipeline, carrying `async_by`.
    defp harness(scope_steps) do
      harness_call =
        call("implementation/0", @caller, scope_steps, %{id: CallHarness.step_id()})

      [harness_call]
      |> row()
      |> put_in([:execution_data, :async_by], @async_by)
      |> put_in([:execution_data, :summary, :answered_by], %{
        pipeline_id: @caller,
        step_id: CallHarness.step_id() <> "-answer"
      })
    end

    test "is one row of the holding pipeline, marked async_by, holding the scope's steps" do
      harness = harness([step("before/0/async/0")])

      assert CalledExecutions.harness_run?(harness)
      refute CalledExecutions.harness_run?(row([step("a")]))

      assert [%{id: @caller, execution_data: data}] = CalledExecutions.rows([harness])
      assert data.summary.async_by == @async_by
      refute Map.has_key?(data.summary, :called_by)
      refute Map.has_key?(data.summary, :answered_by)
      refute Map.has_key?(data, :async_by)
      assert [%{id: "before/0/async/0"}] = data.summary.steps
    end

    test "a pipeline the scope's steps call keeps its called_by row" do
      harness = harness([call("before/0/async/0", @callee, [step("answer")])])

      assert [%{execution_data: run}, %{id: @callee, execution_data: called}] =
               CalledExecutions.rows([harness])

      assert run.summary.async_by == @async_by
      assert called.summary.called_by.step_id == "call-before/0/async/0"
      refute Map.has_key?(called.summary, :async_by)
    end

    # A failed harness: its error, as `Runner.Error.summary/1` records it,
    # names the harness's Call step, with the step that failed under `step`.
    defp failed_harness(calls, failed_step) do
      calls
      |> row()
      |> put_in([:execution_data, :async_by], @async_by)
      |> put_in([:execution_data, :success], false)
      |> put_in([:execution_data, :error_message], "step call-harness (connection): refused")
      |> put_in([:execution_data, :summary, :error], %{
        type: "connection",
        message: "refused",
        step_id: CallHarness.step_id(),
        step: failed_step
      })
    end

    test "a failed run holds the steps that ran and names the scope's step that failed" do
      failed = step("before/0/async/1", "failed") |> Map.put(:error, "refused")

      harness_call =
        call("implementation/0", @caller, [step("before/0/async/0"), failed], %{
          id: CallHarness.step_id(),
          outcome: :failed,
          error: "refused"
        })

      harness =
        failed_harness([harness_call], %{"id" => "fails", "pipeline_id" => @caller})

      assert [%{id: @caller, execution_data: data}] = CalledExecutions.rows([harness])
      assert data.summary.async_by == @async_by
      assert [%{id: "before/0/async/0"}, %{id: "before/0/async/1"}] = data.summary.steps
      assert data.summary.error.step_id == "fails"
      assert data.error_message == "step fails (connection): refused"
      refute data.success
      refute Map.has_key?(data.summary, :called_by)
    end

    test "a run whose call failed before the steps ran is the harness's row, marked" do
      # The harness's Call step failed before calling (no callee recorded).
      failed_call = %{
        id: CallHarness.step_id(),
        path: "implementation/0",
        plugin: "call",
        outcome: :failed,
        error: "refused"
      }

      harness = failed_harness([failed_call], %{"id" => "fails", "pipeline_id" => @caller})

      assert [%{id: @caller, execution_data: data}] = CalledExecutions.rows([harness])
      assert data.summary.async_by == @async_by
      assert data.summary.steps == []
      assert data.summary.error.step_id == "fails"
      assert data.error_message == "step fails (connection): refused"
      refute Map.has_key?(data.summary, :answered_by)
      refute data.success
      refute Map.has_key?(data, :async_by)

      assert [%{summary: summary, success: false}] =
               Engine.build_execution_records(
                 [harness],
                 Ecto.UUID.generate(),
                 Ecto.UUID.generate()
               )

      assert PipelineExecution.async_run?(%{summary: summary})
    end

    test "a step of a pipeline the scope called is not named as the scope's" do
      failed_call = %{
        id: CallHarness.step_id(),
        path: "implementation/0",
        plugin: "call",
        outcome: :failed
      }

      harness = failed_harness([failed_call], %{"id" => "deep", "pipeline_id" => @callee})

      assert [%{execution_data: data}] = CalledExecutions.rows([harness])
      assert data.summary.error.step_id == CallHarness.step_id()
      assert data.error_message == "step call-harness (connection): refused"
    end

    test "the records written for it are the marked row alone" do
      tenant_id = Ecto.UUID.generate()
      harness = harness([step("before/0/async/0")])

      assert [%{summary: summary}] =
               Engine.build_execution_records([harness], Ecto.UUID.generate(), tenant_id)

      assert summary.async_by == @async_by
      assert PipelineExecution.async_run?(%{summary: summary})
      refute PipelineExecution.called?(%{summary: summary})
    end
  end

  describe "a run of a pipeline through a harness" do
    # The run's harness (a trigger's, a message's, an Async step's): a
    # caller of one Call step whose callee is the run pipeline, marked
    # `harness_run?`, carrying no `async_by`. It carries the run pipeline's
    # id, as every harness does.
    defp pipeline_harness(calls) do
      calls
      |> row()
      |> put_in([:execution_data, :pipeline_id], @callee)
      |> put_in([:execution_data, :pipeline_revision], nil)
      |> put_in([:execution_data, :harness_run?], true)
    end

    defp started(steps) do
      call("implementation/0", @callee, steps, %{id: CallHarness.step_id()})
    end

    test "writes the run pipeline's row, not the harness's beside it" do
      harness =
        [started([step("answer")])]
        |> pipeline_harness()
        |> put_in([:execution_data, :summary, :answered_by], %{
          pipeline_id: @callee,
          step_id: CallHarness.step_id() <> "-answer"
        })

      assert CalledExecutions.harness_run?(harness)
      refute CalledExecutions.harness_run?(row([step("a")]))

      assert [%{pipeline_id: pipeline_id, pipeline_revision: 7, summary: summary}] =
               Engine.build_execution_records(
                 [harness],
                 Ecto.UUID.generate(),
                 Ecto.UUID.generate()
               )

      assert pipeline_id == Ecto.UUID.dump!(@callee)
      assert [%{id: "answer"}] = summary.steps
      refute PipelineExecution.async_run?(%{summary: summary})
      refute PipelineExecution.called?(%{summary: summary})
      refute Map.has_key?(summary, :answered_by)
    end

    # `CallHarness.trigger_caller/3` gives the harness the pipeline's On
    # error, so its steps are the harness's own, beside its Call.
    # Told by their recorded section.
    test "the pipeline's On error, run by the harness, is on the run's row" do
      handler = %{
        id: "handle",
        path: "on_error/0",
        section: :on_error,
        plugin: "respond",
        outcome: "responded"
      }

      answer = %{id: CallHarness.step_id() <> "-answer", path: "x/1", plugin: "respond"}

      harness =
        pipeline_harness([started([step("answer", "failed")]), handler, answer])

      assert [%{id: @callee, execution_data: data}] = CalledExecutions.rows([harness])
      assert [%{id: "answer"}, %{id: "handle"}] = data.summary.steps

      failed_call = %{id: CallHarness.step_id(), path: "x/0", plugin: "call", outcome: :failed}

      assert [%{execution_data: failed}] =
               CalledExecutions.rows([pipeline_harness([failed_call, handler, answer])])

      assert [%{id: "handle"}] = failed.summary.steps
    end

    test "a pipeline the run calls keeps its called_by row, not the harness's answer" do
      harness =
        [started([call("answer", @caller, [step("deep")])])]
        |> pipeline_harness()
        |> put_in([:execution_data, :summary, :answered_by], %{pipeline_id: @callee})

      assert [%{execution_data: run}, %{id: @caller, execution_data: called}] =
               CalledExecutions.rows([harness])

      refute Map.has_key?(run.summary, :called_by)
      assert called.summary.called_by.step_id == "call-answer"
      refute Map.has_key?(called.summary, :answered_by)
    end

    test "a run whose call left no entry is the harness's row, with no steps" do
      failed_call = %{
        id: CallHarness.step_id(),
        path: "implementation/0",
        plugin: "call",
        outcome: :failed,
        error: "refused"
      }

      harness = pipeline_harness([failed_call])

      assert [%{pipeline_id: pipeline_id, pipeline_revision: nil, summary: summary}] =
               Engine.build_execution_records(
                 [harness],
                 Ecto.UUID.generate(),
                 Ecto.UUID.generate()
               )

      assert pipeline_id == Ecto.UUID.dump!(@callee)
      assert summary.steps == []
      refute PipelineExecution.called?(%{summary: summary})
    end

    test "the step that started it gives the started pipeline no row in this exchange" do
      async = %{
        id: "audit",
        path: "implementation/0",
        plugin: "async",
        outcome: "started",
        summary: %{pipeline_id: @callee, exchange_id: "run"}
      }

      assert CalledExecutions.rows([row([async])]) == []
    end

    test "where the pipeline ran at the step, as in a test, it is a call" do
      async = %{
        id: "audit",
        path: "implementation/0",
        plugin: "async",
        outcome: "started",
        summary: %{pipeline_id: @callee, dry_run: true},
        calls: [step("answer")]
      }

      assert [%{id: @callee, execution_data: data}] = CalledExecutions.rows([row([async])])
      assert data.summary.called_by.step_id == "audit"

      # One whose pipeline had no step of that phase to run is a call too.
      assert [%{id: @callee}] = CalledExecutions.rows([row([%{async | calls: []}])])
    end
  end
end
