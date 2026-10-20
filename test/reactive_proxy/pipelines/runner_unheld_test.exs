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

  describe "run_body/6 refusing a body over a pipeline's limit" do
    # `refused:` names the pipelines whose limit refuses (`BodyRewrite.refused/5`);
    # the phase runs with `unheld:` for the rest.
    defp refusal(ids) do
      [
        unheld: "body over the limit",
        refused: %{
          type: "body_too_large",
          message: "the request body is over the pipeline's limit of 16 bytes",
          status: 413,
          pipelines: ids
        }
      ]
    end

    defp prepared_as(id, sections) do
      Runner.prepare_pipeline(
        Map.merge(%{id: id, name: id, on_receive: [], on_send: [], on_error: []}, sections),
        %{tenant_id: "t", pipeline_id: id, pipeline_name: id}
      )
    end

    test "the refusing pipeline's body step fails with body_too_large and stops the walk" do
      pipelines = [prepared_as("p", %{on_receive: [@append]})]
      result = Runner.run_body(pipelines, :request_body, <<>>, nil, nil, refusal(["p"]))

      assert result.status == :error
      assert result.error.type == "body_too_large"
      assert result.error.status == 413
      assert [[%{outcome: :failed, error_type: "body_too_large"}]] = result.outcomes
      assert %{status: :error, error: %{type: "body_too_large"}} = Runner.stop(result.exchange)
    end

    test "On error answers a refusal" do
      on_error = %{
        "plugin" => "respond",
        "settings" => %{"status" => "${error.status}", "body" => "${error.type}"}
      }

      pipelines = [prepared_as("p", %{on_receive: [@append], on_error: [on_error]})]
      result = Runner.run_body(pipelines, :request_body, <<>>, nil, nil, refusal(["p"]))

      assert %{status: :respond, answer: %{status: 413, body: "body_too_large"}} =
               Runner.stop(result.exchange)
    end

    test "a pipeline that does not refuse skips its body steps as for an unheld body" do
      pipelines = [prepared_as("other", %{on_receive: [@append]})]
      result = Runner.run_body(pipelines, :request_body, <<>>, nil, nil, refusal(["p"]))

      assert result.status == :cont
      assert [[%{outcome: :skipped, summary: %{reason: "body over the limit"}}]] = result.outcomes
      assert Runner.stop(result.exchange) == nil
    end

    test "a body not held for another reason fails with the refusal's type and status" do
      pipelines = [prepared_as("p", %{on_send: [@append]})]

      result =
        Runner.run_body(pipelines, :response_body, <<>>, nil, nil,
          unheld: "body transformations are off for this tenant",
          refused: %{
            type: "body_unavailable",
            message: "body transformations are off for this tenant",
            status: 502,
            pipelines: ["p"]
          }
        )

      assert result.error.type == "body_unavailable"
      assert result.error.status == 502
      assert result.error.message =~ "body transformations are off"
      assert [[%{outcome: :failed, error_type: "body_unavailable"}]] = result.outcomes
    end

    test "a Respond after the refusing pipeline's body step is not refused" do
      append = Map.put(@append, "on_error", "continue")
      pipelines = [prepared_as("p", %{on_receive: [append, @respond]})]
      result = Runner.run_body(pipelines, :request_body, <<>>, nil, nil, refusal(["p"]))

      assert [[%{outcome: :failed}, %{outcome: :responded}]] = result.outcomes
      assert %{status: :respond} = Runner.stop(result.exchange)
    end

    test "under continue, each body step of the refusing pipeline fails and the walk goes on" do
      append = Map.put(@append, "on_error", "continue")
      pipelines = [prepared_as("p", %{on_receive: [append, append]})]
      result = Runner.run_body(pipelines, :request_body, <<>>, nil, nil, refusal(["p"]))

      assert result.status == :cont
      assert [[%{outcome: :failed}, %{outcome: :failed}]] = result.outcomes
      assert Runner.stop(result.exchange) == nil
    end
  end

  describe "holds_body?/2 and holding_body_steps?/2" do
    test "a body step holds its side's body; Respond, Fail and head steps do not" do
      assert Runner.holding_body_steps?([prepared(:on_receive, [@append])], :request_body)
      refute Runner.holding_body_steps?([prepared(:on_receive, [@append])], :response_body)
      assert Runner.holding_body_steps?([prepared(:on_send, [@validate])], :response_body)
      refute Runner.holding_body_steps?([prepared(:on_receive, [@respond])], :request_body)
      refute Runner.holding_body_steps?([prepared(:on_receive, [@fail])], :request_body)
    end

    test "a Respond placed in the body phase after a body step does not hold the body" do
      pipeline = prepared(:on_receive, [@append, @respond])
      [append, respond] = Runner.section_steps(pipeline, :request_body)

      assert Runner.holds_body?(append, :request_body)
      refute Runner.holds_body?(respond, :request_body)
    end
  end

  describe "run_body/6 with cap:" do
    defp grow(value),
      do: %{
        "plugin" => "transform",
        "settings" => %{"actions" => [%{"action" => "append", "value" => value}]}
      }

    defp capped(over_limit, steps) do
      Runner.prepare_pipeline(
        %{
          id: "p",
          name: "p",
          on_receive: steps,
          on_send: [],
          on_error: [],
          over_limit: over_limit
        },
        %{tenant_id: "t", pipeline_id: "p", pipeline_name: "p"}
      )
    end

    test "a refusing pipeline's step that leaves a body over the cap fails body_too_large" do
      pipelines = [capped("refuse", [grow("0123456789")])]
      result = Runner.run_body(pipelines, :request_body, "abc", nil, nil, cap: 8)

      assert result.error.type == "body_too_large"
      assert result.error.status == 413
      assert result.error.message =~ "over the 8-byte cap"
      assert [[%{outcome: :failed, error_type: "body_too_large"}]] = result.outcomes
    end

    test "a bypassing pipeline's step is not checked against the cap" do
      pipelines = [capped("bypass", [grow("0123456789")])]
      result = Runner.run_body(pipelines, :request_body, "abc", nil, nil, cap: 8)

      assert result.status == :cont
      assert result.body == "abc0123456789"
    end

    test "a body within the cap goes on" do
      pipelines = [capped("refuse", [grow("!")])]
      result = Runner.run_body(pipelines, :request_body, "abc", nil, nil, cap: 8)

      assert result.status == :cont
      assert result.body == "abc!"
    end
  end
end
