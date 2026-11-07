defmodule AlterneraProxy.Testing.Assertions.StepAssertionsTest do
  @moduledoc """
  The `step_called`, `step_outcome`, `step_summary` and spy assertions, counted
  from a run's step outcomes (`StepRuns`), and what keeps them: a retake,
  the draft's helpers.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.TestRun.Compare
  alias AlterneraProxy.Testing.Assertions.Evaluator
  alias AlterneraProxy.Testing.Assertions.StepRuns
  alias AlterneraProxy.Testing.PipelineTestDraft

  @pipeline "p1"

  defp response(steps, extra \\ %{}) do
    Map.merge(%{pipeline_steps: %{@pipeline => steps}}, extra)
  end

  defp step(id, outcome, summary \\ %{}, plugin \\ "request") do
    %{id: id, plugin: plugin, outcome: outcome, summary: summary, error: nil, phase: :request}
  end

  defp assertion(type, fields) do
    Map.merge(
      %{"id" => "a", "type" => type, "enabled" => true, "pipeline_id" => @pipeline},
      fields
    )
  end

  defp evaluate(assertion, response) do
    tree = %{"operator" => "AND", "assertions" => [assertion], "groups" => []}
    {status, _details} = Evaluator.evaluate(tree, %{}, response)
    status
  end

  describe "a spy on a step" do
    @spy %{
      side: :response,
      phase: :response_body,
      input: %{status: 200, headers: %{"X-A" => "1"}, body: ~s({"t":11.2})},
      output: %{status: 201, headers: %{"X-A" => "2"}, body: ~s({"t":12.5,"name":"bo"})}
    }

    defp spied(spy \\ @spy), do: response([Map.put(step("s", :applied), :spy, spy)])

    defp spy(type, fields) do
      assertion(
        type,
        Map.merge(
          %{"step_id" => "s", "side" => "response", "part" => "json", "operator" => "equals"},
          fields
        )
      )
    end

    defp reason(assertion, response) do
      tree = %{"operator" => "AND", "assertions" => [assertion], "groups" => []}
      {:failure, details} = Evaluator.evaluate(tree, %{}, response)
      Compare.results(details)["a"].reason
    end

    test "the whole body takes a test's body checks" do
      whole = fn fields -> spy("step_output", Map.put(fields, "part", "body")) end
      body = @spy.output.body

      assert evaluate(whole.(%{"value" => body}), spied()) == :success
      assert evaluate(whole.(%{"value" => "other"}), spied()) == :failure

      assert evaluate(
               whole.(%{"operator" => "json_path_equals", "path" => "$.t", "value" => "12.5"}),
               spied()
             ) == :success

      assert evaluate(whole.(%{"operator" => "not_empty"}), spied()) == :success
      assert evaluate(whole.(%{"operator" => "is_empty"}), spied()) == :failure

      ignoring = %{
        "value" => body |> Jason.decode!() |> Map.put("t", 0) |> Jason.encode!(),
        "normalize_json" => true,
        "ignore_fields" => "$.t"
      }

      assert evaluate(whole.(ignoring), spied()) == :success
    end

    test "a whole body's failure does not quote the body" do
      row = spy("step_output", %{"part" => "body", "value" => "other"})
      reason = reason(row, spied())

      assert reason =~ "Output response body did not equal the expected value"
      refute reason =~ @spy.output.body
    end

    test "a JSON body needs a path: it is never the whole body" do
      row = spy("step_output", %{"operator" => "exists", "path" => ""})
      assert evaluate(row, spied()) == :failure
    end

    test "Input and Output read what went in and came out" do
      assert evaluate(spy("step_input", %{"path" => "$.t", "value" => "11.2"}), spied()) ==
               :success

      assert evaluate(spy("step_output", %{"path" => "$.t", "value" => "12.5"}), spied()) ==
               :success

      assert evaluate(spy("step_output", %{"path" => "$.t", "value" => "11.2"}), spied()) ==
               :failure
    end

    test "status and a header, whatever its case" do
      status = spy("step_output", %{"part" => "status", "value" => "201"})
      assert evaluate(status, spied()) == :success

      header = spy("step_input", %{"part" => "header", "header_name" => "x-a", "value" => "1"})
      assert evaluate(header, spied()) == :success
    end

    test "contains, exists and matches" do
      contains =
        spy("step_output", %{"part" => "body", "operator" => "contains", "value" => "name"})

      assert evaluate(contains, spied()) == :success

      exists = spy("step_output", %{"operator" => "exists", "path" => "$.name"})
      assert evaluate(exists, spied()) == :success
      assert evaluate(%{exists | "path" => "$.nope"}, spied()) == :failure

      matches =
        spy("step_output", %{"operator" => "matches", "path" => "$.name", "value" => "^b"})

      assert evaluate(matches, spied()) == :success
      assert evaluate(%{matches | "value" => "^x"}, spied()) == :failure
      assert evaluate(%{matches | "value" => "("}, spied()) == :failure
    end

    test "a step that did not run fails, and says why" do
      row = spy("step_output", %{"path" => "$.t", "value" => "1"})
      why = fn response -> reason(row, response) end
      did_not_run = "Step s: did not run (%s), so it has no output"

      assert why.(response([step("s", :skipped)])) ==
               String.replace(did_not_run, "%s", "it runs in a later phase the run did not reach")

      assert why.(response([step("s", :skipped, %{reason: "the body is held"})])) ==
               String.replace(did_not_run, "%s", "it was skipped: the body is held")

      assert why.(response([step("s", :skipped, %{reason: "not_in_phase"})])) ==
               String.replace(did_not_run, "%s", "On error ran in a phase it cannot run in")

      assert why.(response([step("s", :disabled)])) ==
               String.replace(did_not_run, "%s", "it is disabled")

      assert why.(response([%{step("s", :unavailable) | error: "no such plugin"}])) ==
               String.replace(did_not_run, "%s", "it is unavailable: no such plugin")

      assert why.(response([step("s", :unlicensed)])) ==
               String.replace(did_not_run, "%s", "its plugin is not licensed")

      assert why.(%{pipeline_steps: %{}}) ==
               String.replace(did_not_run, "%s", "its pipeline did not run on this request")

      answered = %{answered_by: %{pipeline_id: @pipeline, step_id: "mock-1", kind: :answer}}

      assert why.(response([], answered)) ==
               String.replace(
                 did_not_run,
                 "%s",
                 "the run never reached it: step mock-1 answered first"
               )

      assert why.(response([])) ==
               String.replace(
                 did_not_run,
                 "%s",
                 "the run never reached it: it is not in the pipeline, " <>
                   "or it is on a path the run did not take"
               )
    end

    test "a step that ran on the other side says so" do
      row = spy("step_output", %{"side" => "request", "part" => "url", "value" => "x"})
      assert reason(row, spied()) == "Step s: did not run on the request"
    end

    test "a failure carries no recorded value, and notes a cut body" do
      row = spy("step_output", %{"path" => "$.t", "value" => "1"})

      assert reason(row, spied()) ==
               "Step s: Output response JSON body $.t did not equal the expected value"

      cut = put_in(@spy, [:output, :truncated], true)
      assert reason(row, spied(cut)) =~ "only the body's start was kept"
      refute reason(row, spied()) =~ "12.5"
    end

    test "a retake keeps a spy" do
      row = spy("step_output", %{"value" => "x"})
      observed = %{response: %{status: 200, headers: %{}, body: ""}}
      kept = Compare.retake(%{"assertions" => [row], "groups" => []}, observed)
      assert row in kept["assertions"]
    end

    test "a retake renews a failing equality, and nothing else" do
      failing = spy("step_output", %{"path" => "$.t", "value" => "1"})
      contains = spy("step_output", %{"part" => "body", "operator" => "contains", "value" => "z"})
      holding = spy("step_output", %{"path" => "$.t", "value" => "12.5"})
      observed = Map.put(spied(), :response, %{status: 200, headers: %{}, body: ""})

      kept =
        Compare.retake(%{"assertions" => [failing, contains, holding], "groups" => []}, observed)

      assert %{failing | "value" => "12.5"} in kept["assertions"]
      assert contains in kept["assertions"]
      assert holding in kept["assertions"]
    end

    test "the phase that ran decides a step's outcome, as the diagram shows it" do
      assert StepRuns.overall([step("s", :skipped), step("s", :applied)]) == "applied"
      assert StepRuns.overall([]) == "not run"
    end
  end

  describe "step_called" do
    test "exactly counts the step's runs" do
      called =
        assertion("step_called", %{"step_id" => "s", "operator" => "exactly", "value" => 1})

      assert evaluate(called, response([step("s", :applied)])) == :success
      assert evaluate(%{called | "value" => 2}, response([step("s", :applied)])) == :failure
    end

    test "at least" do
      called =
        assertion("step_called", %{"step_id" => "s", "operator" => "at_least", "value" => 1})

      assert evaluate(called, response([step("s", :applied)])) == :success
      assert evaluate(%{called | "value" => 2}, response([step("s", :applied)])) == :failure
    end

    test "never: a step that did not run holds, one that ran fails" do
      never = assertion("step_called", %{"step_id" => "s", "operator" => "never", "value" => 0})

      assert evaluate(never, response([step("other", :applied)])) == :success
      assert evaluate(never, response([step("s", :applied)])) == :failure
    end

    test "a step never reached counts 0" do
      called =
        assertion("step_called", %{"step_id" => "s", "operator" => "exactly", "value" => 0})

      assert evaluate(called, response([])) == :success
      assert StepRuns.calls(called, response([])) == 0
    end

    test "a skipped or disabled step counts 0" do
      called = assertion("step_called", %{"step_id" => "s"})

      assert StepRuns.calls(called, response([step("s", :skipped)])) == 0
      assert StepRuns.calls(called, response([step("s", :disabled)])) == 0
    end

    test "a step run on both sides counts the side it ran most on, once" do
      called = assertion("step_called", %{"step_id" => "s"})
      request = step("s", :applied)
      response_side = %{request | phase: :response}

      assert StepRuns.calls(called, response([request, response_side])) == 1
      assert StepRuns.calls(called, response([request, request])) == 2
    end

    test "a step of a called pipeline is counted through its Call step" do
      call = %{step("c", :applied, %{pipeline_id: "p2"}, "call") | phase: :request}
      call = Map.put(call, :calls, [step("inner", :applied)])
      called = assertion("step_called", %{"pipeline_id" => "p2", "step_id" => "inner"})

      assert StepRuns.calls(called, response([call])) == 1
    end

    test "the Upstream, which reports no step, counts what answered" do
      called = assertion("step_called", %{"step_id" => "up", "upstream" => true})
      forward = response([], %{answered_by: %{kind: :forward, pipeline_id: @pipeline}})

      assert StepRuns.calls(called, forward) == 1
      assert StepRuns.calls(called, response([], %{answered_by: %{kind: :mock}})) == 0
    end
  end

  describe "step_outcome" do
    test "equals and not equals, a step not reached being not run" do
      outcome =
        assertion("step_outcome", %{
          "step_id" => "s",
          "operator" => "equals",
          "value" => "applied"
        })

      assert evaluate(outcome, response([step("s", :applied)])) == :success
      assert evaluate(outcome, response([step("s", :error)])) == :failure
      assert evaluate(outcome, response([])) == :failure

      not_run = %{outcome | "value" => "not run"}
      assert evaluate(not_run, response([])) == :success
    end
  end

  describe "step_summary" do
    setup do
      {:ok, steps: response([step("s", :applied, %{status: 201, call: %{url: "http://a/b"}})])}
    end

    test "equals a dotted field", %{steps: steps} do
      summary =
        assertion("step_summary", %{
          "step_id" => "s",
          "field" => "status",
          "operator" => "equals",
          "value" => "201"
        })

      assert evaluate(summary, steps) == :success
      assert evaluate(%{summary | "value" => "500"}, steps) == :failure
    end

    test "contains and exists", %{steps: steps} do
      contains =
        assertion("step_summary", %{
          "step_id" => "s",
          "field" => "call.url",
          "operator" => "contains",
          "value" => "a/b"
        })

      exists = %{contains | "operator" => "exists", "field" => "status"}
      missing = %{exists | "field" => "nope"}

      assert evaluate(contains, steps) == :success
      assert evaluate(exists, steps) == :success
      assert evaluate(missing, steps) == :failure
    end

    test "a step that did not run fails, and says why" do
      summary =
        assertion("step_summary", %{"step_id" => "s", "field" => "status", "operator" => "exists"})

      assert evaluate(summary, response([])) == :failure

      tree = %{"operator" => "AND", "assertions" => [summary], "groups" => []}
      {:failure, details} = Evaluator.evaluate(tree, %{}, response([step("s", :disabled)]))
      assert Compare.results(details)["a"].reason == "Step s did not run (it is disabled)"
    end
  end

  describe "Compare" do
    test "a retake keeps the step assertions beside what was taken" do
      called = assertion("step_called", %{"step_id" => "s", "operator" => "never", "value" => 0})

      before = %{
        "operator" => "AND",
        "assertions" => [called, %{"id" => "old", "type" => "status_code", "value" => "200"}],
        "groups" => []
      }

      taken = Compare.retake(before, %{status_code: 201, headers: %{}, body: ""})

      assert called in Compare.step_assertions(taken)
      refute Enum.any?(taken["assertions"], &(&1["id"] == "old"))
    end

    test "results names each assertion's outcome, leaving out the disabled" do
      called =
        assertion("step_called", %{"step_id" => "s", "operator" => "exactly", "value" => 2})

      off = %{called | "id" => "b", "enabled" => false}
      tree = %{"operator" => "AND", "assertions" => [called, off], "groups" => []}

      {:failure, details} = Evaluator.evaluate(tree, %{}, response([step("s", :applied)]))

      assert %{"a" => %{passed: false, actual: 1, reason: reason}} = Compare.results(details)
      assert reason =~ "called 1 time"
      refute Map.has_key?(Compare.results(details), "b")
      assert Compare.results(nil) == %{}
    end
  end

  describe "PipelineTestDraft" do
    setup do
      {:ok,
       draft: %{"expectations" => %{"operator" => "AND", "assertions" => [], "groups" => []}}}
    end

    test "an assertion added names its step, and goes", %{draft: draft} do
      step = %{"pipeline_id" => @pipeline, "step_id" => "s"}
      added = PipelineTestDraft.new_assertion("step_called", step)
      draft = PipelineTestDraft.add_assertion(draft, added)

      assert [%{"step_id" => "s", "operator" => "exactly", "value" => 1}] =
               PipelineTestDraft.step_assertions(draft, @pipeline, "s")

      assert PipelineTestDraft.step_assertions(draft, @pipeline, "other") == []
      draft = PipelineTestDraft.remove_assertion(draft, added["id"])
      assert PipelineTestDraft.step_assertions(draft, @pipeline, "s") == []
    end

    test "a count stays a number, and a bad one is not taken", %{draft: draft} do
      step = %{"pipeline_id" => @pipeline, "step_id" => "s"}
      added = PipelineTestDraft.new_assertion("step_called", step)
      draft = PipelineTestDraft.add_assertion(draft, added)

      draft = PipelineTestDraft.put_assertion(draft, added["id"], %{"value" => "3"})
      assert [%{"value" => 3}] = PipelineTestDraft.step_assertions(draft, @pipeline, "s")

      draft = PipelineTestDraft.put_assertion(draft, added["id"], %{"value" => "-1"})
      assert [%{"value" => 3}] = PipelineTestDraft.step_assertions(draft, @pipeline, "s")
    end
  end
end
