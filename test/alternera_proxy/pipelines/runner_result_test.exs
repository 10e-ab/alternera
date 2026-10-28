defmodule AlterneraProxy.Pipelines.RunnerResultTest do
  @moduledoc """
  `run_request/2`, `run_response/3` and `run_body/5` return a
  `Runner.Result`. For a section of plain steps whose steps all go on, the
  result is `:cont` with the message, the outcomes and the exchange the
  phase produced, each outcome keyed by the step's id and path.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Result

  @request %{method: "GET", host: "h", url: "http://h/", headers: %{}}

  defp pipeline(sections, continue \\ false) do
    sections = Map.put(sections, :continue, continue)

    Map.merge(
      %{id: "pipeline-1", name: "p", tenant_id: "tenant-1"},
      Runner.prepare(sections, %{
        tenant_id: "tenant-1",
        pipeline_id: "pipeline-1",
        pipeline_name: "p"
      })
    )
  end

  defp set(name, value, id),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp append(id),
    do: %{
      "id" => id,
      "plugin" => "transform",
      "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
    }

  test "run_request/2: a Result with the request, outcomes by id and path" do
    result =
      Runner.run_request(
        pipeline(%{on_receive: [set("X-A", "1", "a"), set("X-B", "2", "b")]}),
        @request
      )

    assert %Result{status: :cont, answer: nil, error: nil} = result
    assert result.message.headers == %{"X-A" => "1", "X-B" => "2"}

    assert [
             # An outcome names the flow as its section; the path keeps the
             # stored position.
             %{id: "a", path: "on_receive/0", section: :flow, phase: :request},
             %{id: "b", path: "on_receive/1"}
           ] =
             result.outcomes
  end

  test "run_response/3: a Result with the response and per-pipeline outcomes" do
    result =
      Runner.run_response([pipeline(%{on_send: [set("X-R", "1", "r")]})], %{
        status: 200,
        headers: %{}
      })

    assert %Result{
             status: :cont,
             outcomes: [[%{id: "r", path: "on_send/0", phase: :response}]]
           } = result

    assert result.message.headers["X-R"] == "1"
    assert result.exchange.response == result.message
    assert Runner.stop(result.exchange) == nil
  end

  test "run_body/5: a Result with the body and per-pipeline outcomes" do
    result =
      Runner.run_body(
        [pipeline(%{on_send: [append("t")]})],
        :response_body,
        "x",
        "text/plain"
      )

    assert %Result{status: :cont, body: "x!", content_type: "text/plain"} = result
    assert [[%{id: "t", path: "on_send/0", phase: :response_body}]] = result.outcomes
  end

  test "a pipeline without the phase's section gives an empty list" do
    result =
      Runner.run_response([pipeline(%{on_receive: [set("X", "1", "x")]})], %{
        status: 200,
        headers: %{}
      })

    assert result.outcomes == [[]]
  end

  test "applied/2 puts the directives, outcomes and the result's summary on the pipeline" do
    pipeline = pipeline(%{on_receive: [set("X-A", "1", "a")]})
    result = Runner.run_request(pipeline, @request)
    applied = Runner.applied(pipeline, result)

    assert applied.step_outcomes == result.outcomes
    assert applied.directives == %{}
    assert %{status: :cont, pipeline_id: "pipeline-1"} = applied.result
  end

  test "cascade_step/2 goes on only for a continue pipeline whose steps went on" do
    pipeline = pipeline(%{on_receive: [set("X-A", "1", "a")]})

    assert {_request, _applied, false} = Runner.cascade_step(pipeline, @request)

    # The cascade reads the prepared pivot: `continue: true` goes into the
    # map `Runner.prepare/2` reads, which makes a Continue of it.
    continuing = pipeline(%{on_receive: [set("X-A", "1", "a")]}, true)
    assert {request, _applied, true} = Runner.cascade_step(continuing, @request)

    assert request.headers["X-A"] == "1"
  end
end
