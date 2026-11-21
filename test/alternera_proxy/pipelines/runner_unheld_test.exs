defmodule AlterneraProxy.Pipelines.RunnerUnheldTest do
  @moduledoc """
  A body phase the codec holds no body for (`Runner.run_body/6`'s
  `unheld:`) still runs the steps that must run: a Validate, which fails,
  and a Respond or Fail placed in the body phase because a body step comes
  before it (`any_phase?`), which answers or fails. A message without a
  body by the protocol (`bodiless: true`) runs only the latter: a Validate
  has nothing to check; a Validate API definition (`runs_bodiless: true`)
  still checks the status. `Runner.runs_unheld?/3` says whether the phase
  must run at all.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Proxy.Streaming.BodyRewrite
  alias AlterneraProxy.Proxy.Streaming.BodyRewrite.Unheld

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

  describe "a request sent without a body" do
    # A compiled definition with one bodiless operation, as the host hands
    # a Validate API definition step.
    @orders %{
      "name" => "Orders",
      "revision" => 1,
      "base_path" => "",
      "operations" => [
        %{
          "method" => "GET",
          "path" => "/orders",
          "parameters" => [],
          "request_body" => nil,
          "responses" => %{}
        }
      ]
    }

    test "reaches a step that requires the body as absent, not as unheld" do
      step = %{
        "plugin" => "validate_api",
        "settings" => %{"direction" => "request", "api_definition" => @orders}
      }

      pipelines = [prepared(:on_receive, [step])]

      exchange =
        Runner.exchange(%{
          id: "e",
          method: "GET",
          url: "http://h/orders",
          path: "/orders",
          headers: %{}
        })

      assert {:unchanged, [[checked]], passed} =
               BodyRewrite.unheld(pipelines, :request, "request has no body", nil, exchange)

      assert checked.summary.validated == true
      assert Runner.stop(passed) == nil

      # Without `absent:` the same step is told only that the body was not
      # held, and fails.
      result =
        Runner.run_body(pipelines, :request_body, <<>>, nil, exchange,
          unheld: "request has no body"
        )

      assert %{status: :error} = Runner.stop(result.exchange)
    end
  end

  describe "a response without a body by the protocol" do
    @only_200 %{
      "name" => "Orders",
      "revision" => 1,
      "base_path" => "",
      "operations" => [
        %{
          "method" => "GET",
          "path" => "/orders",
          "parameters" => [],
          "request_body" => nil,
          "responses" => %{"200" => %{"content" => %{}, "headers" => []}}
        }
      ]
    }

    # A Validate API definition step says `runs_bodiless: true`: a 204 the
    # definition does not give still has its status checked, where a
    # Validate JSON beside it is skipped.
    test "runs a Validate API definition step, which checks the status" do
      step = %{
        "plugin" => "validate_api",
        "settings" => %{"direction" => "response", "api_definition" => @only_200}
      }

      pipelines = [prepared(:on_send, [@validate, step])]
      assert Runner.runs_unheld?(pipelines, :response_body, bodiless: true)

      request = %{id: "e", method: "GET", url: "http://h/orders", path: "/orders", headers: %{}}
      exchange = %{Runner.exchange(request) | response: %{status: 204, headers: %{}}}

      result =
        Runner.run_body(pipelines, :response_body, <<>>, nil, exchange,
          unheld: "response has no body",
          bodiless: true
        )

      assert [[validate, checked]] = result.outcomes
      assert validate.outcome == :skipped
      assert checked.outcome == :failed
      assert checked.error =~ "no response for status 204"
    end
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

  # On error runs in the body phase it failed in, on the same body: one
  # not held is refused, skipped or run in a handler as in the flow, by the
  # handler's own pipeline's `over_limit`.
  describe "run_body/6 with On error on a body not held" do
    defp handling(over_limit, flow, on_error) do
      Runner.prepare_pipeline(
        %{
          id: "p",
          name: "p",
          on_receive: flow,
          on_send: [],
          on_error: on_error,
          over_limit: over_limit
        },
        %{tenant_id: "t", pipeline_id: "p", pipeline_name: "p"}
      )
    end

    test "a refusing handler's body step fails, its error goes outward, the exchange fails closed" do
      pipelines = [handling("refuse", [@append], [@append, @respond])]
      result = Runner.run_body(pipelines, :request_body, <<>>, nil, nil, refusal(["p"]))

      assert result.status == :error

      assert %{status: :error, error: %{type: "body_too_large", cause: cause}} =
               Runner.stop(result.exchange)

      assert cause.type == "body_too_large"

      assert [[%{outcome: :failed, error_type: "body_too_large"}, handler_append]] =
               result.outcomes

      assert handler_append.outcome == :failed
      assert handler_append.error_type == "body_too_large"
    end

    test "a handler with only a Respond still answers" do
      pipelines = [handling("refuse", [@append], [@respond])]
      result = Runner.run_body(pipelines, :request_body, <<>>, nil, nil, refusal(["p"]))

      assert %{status: :respond, answer: %{status: 200, body: "answered"}} =
               Runner.stop(result.exchange)
    end

    # No flow holds the body, so no flow step is refused, but the error a
    # bypassing inner pipeline's Fail raises reaches an outer pipeline that
    # refuses: its On error body step fails as a flow step would.
    test "a refusing handler's body step fails although no flow step holds the body" do
      outer = prepared_as("outer", %{on_error: [@append, @respond]})

      inner =
        Runner.prepare_pipeline(
          %{
            id: "inner",
            name: "inner",
            on_receive: [@append, @fail],
            on_send: [],
            on_error: [],
            over_limit: "bypass"
          },
          %{tenant_id: "t", pipeline_id: "inner", pipeline_name: "inner"}
        )

      assert {:unchanged, [outer_outcomes, inner_outcomes], exchange} =
               BodyRewrite.unheld([outer, inner], :request, Unheld.transformations_off())

      assert [%{outcome: :skipped}, %{outcome: :failed, error_type: "refused"}] = inner_outcomes
      assert [%{outcome: :failed, error_type: "body_unavailable"}] = outer_outcomes

      assert %{status: :error, error: %{type: "body_unavailable", status: 502}} =
               Runner.stop(exchange)
    end

    # A coded body that decodes past the instance's ceiling is refused as
    # one read past it is: the codec's 413 stands over On error's 200.
    test "past the ceiling the body is refused whatever On error answers" do
      pipeline = prepared_as("p", %{on_receive: [@append], on_error: [@respond]})
      unheld = Unheld.over_hold(%{ceiling?: true, cap: 100}, :request)

      assert {:unchanged, [[%{outcome: :failed, error_type: "body_too_large"} | _]], exchange} =
               BodyRewrite.unheld([pipeline], :request, unheld)

      assert %{status: :error, error: %{type: "body_too_large", status: 413}} =
               Runner.stop(exchange)
    end

    test "a bypassing handler's body step is skipped and its Respond answers" do
      pipelines = [handling("bypass", [@append, @fail], [@append, @respond])]
      result = Runner.run_body(pipelines, :request_body, <<>>, nil, nil, refusal([]))

      assert [[flow_append, %{outcome: :failed}, handler_append, %{outcome: :responded}]] =
               result.outcomes

      assert flow_append.outcome == :skipped
      assert handler_append.outcome == :skipped
      assert handler_append.summary.reason == "body over the limit"

      assert %{status: :respond, answer: %{status: 200, body: "answered"}} =
               Runner.stop(result.exchange)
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

    test "a warning pipeline's step that leaves a body over the cap goes on, marked" do
      pipelines = [capped("warn", [grow("0123456789")])]
      result = Runner.run_body(pipelines, :request_body, "abc", nil, nil, cap: 8)

      assert result.status == :cont
      assert result.body == "abc0123456789"
      assert [[%{outcome: :applied, summary: %{over_limit: note}}]] = result.outcomes
      assert note =~ "the request body this step left is 13 bytes, over the 8-byte limit"
    end

    test "in a message run a warning pipeline's step that leaves a body over the cap fails" do
      pipelines = [capped("warn", [grow("0123456789")])]
      exchange = Runner.exchange(%{method: "POST", path: "/", pipeline_no_bypass: true})
      result = Runner.run_body(pipelines, :request_body, "abc", nil, exchange, cap: 8)

      assert result.error.type == "body_too_large"
    end

    test "a body within the cap goes on" do
      pipelines = [capped("refuse", [grow("!")])]
      result = Runner.run_body(pipelines, :request_body, "abc", nil, nil, cap: 8)

      assert result.status == :cont
      assert result.body == "abc!"
    end
  end
end
