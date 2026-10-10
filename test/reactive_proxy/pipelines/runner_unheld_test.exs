defmodule ReactiveProxy.Pipelines.RunnerUnheldTest do
  @moduledoc """
  A body phase the codec holds no body for (`Runner.run_body/6`'s
  `unheld:`) still runs the steps that must run: a Validate, which fails,
  and a Respond or Fail placed in the body phase because a body step comes
  before it (`any_phase?`), which answers or fails. A message without a
  body by the protocol (`bodiless: true`) runs only the latter: a Validate
  has nothing to check. `Runner.runs_unheld?/3` says whether the phase
  must run at all.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.Runner

  @append %{
    "plugin" => "transform",
    "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
  }
  @respond %{
    "plugin" => "respond",
    "settings" => %{"status" => 200, "body" => "answered", "content_type" => "text/plain"}
  }
  @fail %{"plugin" => "fail", "settings" => %{"type" => "refused", "message" => "no"}}
  @validate %{"plugin" => "validate", "settings" => %{"schema" => %{"type" => "object"}}}

  defp prepared(section, steps) do
    Runner.prepare_pipeline(
      %{id: "p", name: "p", on_receive: [], on_send: [], on_error: []}
      |> Map.put(section, steps),
      %{tenant_id: "t", pipeline_id: "p", pipeline_name: "p"}
    )
  end

  describe "runs_unheld?/3" do
    test "a Respond or Fail after a body step must run, bodiless or not" do
      for last <- [@respond, @fail] do
        pipelines = [prepared(:on_receive, [@append, last])]
        assert Runner.runs_unheld?(pipelines, :request_body)
        assert Runner.runs_unheld?(pipelines, :request_body, bodiless: true)
        refute Runner.runs_unheld?(pipelines, :response_body)
      end
    end

    test "a Respond with no body step before it is in the head phase, not the body's" do
      refute Runner.runs_unheld?([prepared(:on_receive, [@respond])], :request_body)
    end

    test "a Validate must run unless the message has no body by the protocol" do
      pipelines = [prepared(:on_send, [@validate])]
      assert Runner.runs_unheld?(pipelines, :response_body)
      refute Runner.runs_unheld?(pipelines, :response_body, bodiless: true)
    end

    test "a body step alone need not run" do
      refute Runner.runs_unheld?([prepared(:on_receive, [@append])], :request_body)
      refute Runner.runs_unheld?(:none, :request_body)
    end
  end

  describe "run_body/6 without a body" do
    test "unheld: the body step is skipped, the Respond answers" do
      pipelines = [prepared(:on_receive, [@append, @respond])]

      result =
        Runner.run_body(pipelines, :request_body, <<>>, nil, nil, unheld: "request has no body")

      assert [[append, respond]] = result.outcomes
      assert append.outcome == :skipped
      assert append.summary.reason == "request has no body"
      assert respond.outcome == :responded

      assert %{status: :respond, answer: %{status: 200, body: "answered"}} =
               Runner.stop(result.exchange)
    end

    test "unheld: a Fail after a body step fails" do
      pipelines = [prepared(:on_receive, [@append, @fail])]
      result = Runner.run_body(pipelines, :request_body, <<>>, nil, nil, unheld: "over the cap")

      assert %{status: :error} = Runner.stop(result.exchange)
    end

    test "bodiless: the Respond answers, a Validate is skipped" do
      pipelines = [prepared(:on_send, [@validate, @respond])]

      result =
        Runner.run_body(pipelines, :response_body, <<>>, nil, nil,
          unheld: "response has no body",
          bodiless: true
        )

      assert [[validate, respond]] = result.outcomes
      assert validate.outcome == :skipped
      assert respond.outcome == :responded
      assert %{status: :respond} = Runner.stop(result.exchange)
    end

    test "unheld without bodiless: a Validate fails and stops the walk" do
      pipelines = [prepared(:on_send, [@validate, @respond])]

      result =
        Runner.run_body(pipelines, :response_body, <<>>, nil, nil, unheld: "over the cap")

      assert [[%{outcome: :failed} | _]] = result.outcomes
      assert %{status: :error} = Runner.stop(result.exchange)
    end
  end
end
