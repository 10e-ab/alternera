defmodule AlterneraProxy.Pipelines.ConfiguredSkipTest do
  @moduledoc """
  A Configuration step's `response_check: skip` for Validate API definition
  (`configurable: :only`, `configurable_on: :response`, the field's
  `skips`) turns its steps in After off for the requests it matches: each
  records `skipped`, runs no check and asks for no response body, so the
  proxy holds none for it (`Runner.skip_configured/1`), in a called
  pipeline too. `request_check: skip` does the same for the steps that
  check the request, in Before and in an Implementation. Each reaches only
  its own side's steps.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugin
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugins.ValidateApi
  alias AlterneraProxy.Proxy.Streaming.BodyRewrite

  @definition %{
    "name" => "Orders",
    "revision" => 1,
    "base_path" => "",
    "operations" => [
      %{
        "method" => "GET",
        "path" => "/orders",
        "parameters" => [],
        "request_body" => nil,
        "responses" => %{
          "200" => %{
            "content" => %{"application/json" => %{"type" => "object"}},
            "headers" => []
          }
        }
      }
    ]
  }

  @check_response %{
    "id" => "check-response",
    "plugin" => "validate_api",
    "settings" => %{"direction" => "response", "api_definition" => @definition}
  }

  @check_request %{
    "id" => "check-request",
    "plugin" => "validate_api",
    "settings" => %{"direction" => "request", "api_definition" => @definition}
  }

  @respond %{
    "id" => "answer",
    "plugin" => "respond",
    "settings" => %{"status" => 200, "body" => "answered", "content_type" => "text/plain"}
  }

  defp configure(value, id \\ "settings", key \\ "response_check"),
    do: %{
      "id" => id,
      "plugin" => "configuration",
      "settings" => %{"plugins" => %{"validate_api" => %{key => value}}}
    }

  defp configure_requests(value), do: configure(value, "request-settings", "request_check")

  defp pipeline(on_receive, on_send, tenant \\ "t") do
    Runner.prepare_pipeline(
      %{
        id: "p",
        name: "p",
        priority: 100,
        on_receive: on_receive,
        on_send: on_send,
        on_error: [],
        continue: false
      },
      %{tenant_id: tenant, pipeline_id: "p", pipeline_name: "p"}
    )
  end

  defp request(path \\ "/orders"),
    do: %{
      id: "exch-1",
      method: "GET",
      host: "h",
      url: "http://h" <> path,
      path: path,
      headers: %{},
      tenant_id: "t"
    }

  defp cascade(pipeline, request \\ request()) do
    {next, applied, _continue?} = Runner.cascade_step(pipeline, request)
    Runner.finish_cascade(next, [applied])
  end

  defp respond_with(applied, request, status, body) do
    exchange = Runner.exchange(request)
    response = %{status: status, headers: %{"content-type" => "application/json"}}
    head = Runner.run_response(applied, response, exchange)

    exchange = %{
      head.exchange
      | response: %{status: status, headers: %{"content-type" => "application/json"}}
    }

    {head, Runner.run_body(applied, :response_body, body, "application/json", exchange)}
  end

  defp outcomes(result), do: List.flatten(result.outcomes)
  defp outcome(result, id), do: Enum.find(outcomes(result), &(&1.id == id))

  # Outcomes, a Call's callee's among them.
  defp all_outcomes(result), do: Enum.flat_map(outcomes(result), &with_called/1)

  defp with_called(%{calls: [_ | _] = calls} = outcome),
    do: [outcome | Enum.flat_map(List.flatten(calls), &with_called/1)]

  defp with_called(outcome), do: [outcome]

  describe "the schema" do
    test "response_check is set only by a Configuration step, on a response step only" do
      assert Plugin.configurable?(ValidateApi, "response_check", %{"direction" => "response"})
      refute Plugin.configurable?(ValidateApi, "response_check", %{"direction" => "request"})
      refute Plugin.configurable?(ValidateApi, "response_check", %{"direction" => "answer"})
      # The Configuration step's own list offers it.
      assert Plugin.configurable?(ValidateApi, "response_check")
      assert Plugin.configurable?(ValidateApi, "request_check", %{"direction" => "request"})
      assert Plugin.configurable?(ValidateApi, "request_check", %{"direction" => "answer"})
      refute Plugin.configurable?(ValidateApi, "request_check", %{"direction" => "response"})

      assert Plugin.skip_values(ValidateApi) == %{
               "request_check" => ["skip"],
               "response_check" => ["skip"]
             }

      # What a mismatch is stays the step's own.
      refute Plugin.configurable?(ValidateApi, "on_invalid")
    end

    test "a step never stores it" do
      settings = %{"direction" => "response", "api_definition" => "Orders"}

      for key <- ["request_check", "response_check"], value <- ["skip", "run"] do
        assert {:error, messages} = CallAdapter.init(ValidateApi, Map.put(settings, key, value))
        assert Enum.any?(messages, &(&1 =~ key))
      end

      assert {:ok, _opts} = CallAdapter.init(ValidateApi, settings)
    end
  end

  describe "skip from a Configuration step" do
    test "leaves the response body out of what the exchange needs" do
      {_request, plain} = cascade(pipeline([], [@check_response]))
      assert Runner.needs_phase?(plain, :response_body)

      assert BodyRewrite.pipelines_for(plain, :response) != []

      {_request, skipped} = cascade(pipeline([configure("skip")], [@check_response]))
      refute Runner.needs_phase?(skipped, :response_body)
      refute Runner.holding_body_steps?(skipped, :response_body)
      # The doors hold and run the response body for these pipelines only.
      assert BodyRewrite.pipelines_for(skipped, :response) == []
      # The head phase still runs, where the walk records the skip.
      assert Runner.needs_phase?(skipped, :response)
    end

    test "records the step skipped, naming why, and checks nothing" do
      {request, applied} = cascade(pipeline([configure("skip")], [@check_response]))

      # A 500 the definition does not give would fail the step.
      {head, body} = respond_with(applied, request, 500, ~s({"error":1}))

      assert %{outcome: :skipped, summary: %{reason: reason}} = outcome(head, "check-response")
      assert reason == "a Configuration step set response_check to skip"
      assert head.status == :cont
      assert body.status == :cont
      refute Enum.any?(outcomes(body), &(&1.id == "check-response" and &1.outcome != :skipped))
    end

    test "a step after the skipped one still runs, on a body the proxy does not hold" do
      {_request, applied} = cascade(pipeline([configure("skip")], [@check_response, @respond]))

      refute Runner.holding_body_steps?(applied, :response_body)
      assert Runner.runs_unheld?(applied, :response_body)
    end

    test "never reaches a step in Before" do
      # The request's path is one the definition does not have: 404, in
      # the request head phase, where the step's head run finds no
      # operation.
      result =
        Runner.run_request(pipeline([configure("skip"), @check_request], []), request("/missing"))

      assert %{outcome: :failed, error: error} = outcome(result, "check-request")
      assert error =~ "/missing"
    end

    test "a later Configuration step's run turns the check back on" do
      {request, applied} =
        cascade(pipeline([configure("skip"), configure("run", "staging")], [@check_response]))

      assert Runner.needs_phase?(applied, :response_body)
      # A status the definition does not give fails on the response head.
      {head, _body} = respond_with(applied, request, 500, ~s({}))
      assert %{outcome: :failed} = outcome(head, "check-response")
    end
  end

  describe "request_check skip from a Configuration step" do
    test "skips a step in Before: no check, no request body held" do
      {_request, plain} = cascade(pipeline([@check_request], []))
      assert Runner.needs_phase?(plain, :request_body)

      {request, skipped} =
        cascade(pipeline([configure_requests("skip"), @check_request], []), request("/missing"))

      refute Runner.needs_phase?(skipped, :request_body)
      assert BodyRewrite.pipelines_for(skipped, :request) == []

      # Recorded in the request head phase; a path the definition does not
      # have goes on.
      result =
        Runner.run_request(pipeline([configure_requests("skip"), @check_request], []), request)

      assert result.status == :cont

      assert %{
               outcome: :skipped,
               summary: %{reason: "a Configuration step set request_check to skip"}
             } =
               outcome(result, "check-request")
    end

    test "skips a step in an Implementation of own steps" do
      own =
        Map.merge(
          %{id: "p", name: "p", priority: 100, continue: false},
          Runner.prepare(
            %{
              before: [configure_requests("skip")],
              implementation: [
                Map.update!(@check_request, "settings", &Map.delete(&1, "direction")),
                @respond
              ]
            },
            %{tenant_id: "t", pipeline_id: "p"}
          )
        )

      {_request, applied} = cascade(own, request("/missing"))
      # The Respond after it follows a body step, so the phase still runs,
      # on a body the proxy does not hold.
      refute Runner.holding_body_steps?(applied, :request_body)

      result = Runner.run_request(own, request("/missing"))

      assert %{
               outcome: :skipped,
               summary: %{reason: "a Configuration step set request_check to skip"}
             } =
               outcome(result, "check-request")
    end

    test "leaves the steps in After checking" do
      {request, applied} = cascade(pipeline([configure_requests("skip")], [@check_response]))

      assert Runner.needs_phase?(applied, :response_body)
      # A status the definition does not give fails on the response head.
      {head, _body} = respond_with(applied, request, 500, ~s({}))
      assert %{outcome: :failed} = outcome(head, "check-response")
    end
  end

  describe "a skipped step in a For each" do
    test "is recorded skipped in the phase the loop walks its steps in" do
      loop = %{
        "id" => "loop",
        "type" => "for_each",
        "steps" => [
          Map.update!(@check_request, "settings", &Map.delete(&1, "direction")),
          %{"id" => "done", "plugin" => "return", "settings" => %{"value" => "${input.item}"}}
        ],
        "settings" => %{
          "each" => %{"in" => "request_body", "path" => "$.items"},
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
        }
      }

      {request, applied} = cascade(pipeline([configure_requests("skip"), loop], []))

      result =
        Runner.run_body(
          applied,
          :request_body,
          ~s({"items":[1]}),
          "application/json",
          Runner.exchange(request)
        )

      assert %{
               outcome: :skipped,
               summary: %{reason: "a Configuration step set request_check to skip"}
             } =
               Enum.find(all_outcomes(result), &(&1.id == "check-request"))
    end
  end

  describe "a skipped step in a called pipeline" do
    setup do
      tenant = "tenant-#{System.unique_integer([:positive])}"
      on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)

      checks = %{
        id: "checks",
        name: "checks",
        tenant_id: tenant,
        before: [],
        implementation: [],
        after: [Map.update!(@check_response, "settings", &Map.delete(&1, "direction"))],
        on_error: []
      }

      :ets.insert(:pipelines_cache, {{tenant, :pipelines}, [checks]})

      call = %{
        "id" => "call-checks",
        "plugin" => "call",
        "settings" => %{"pipeline_id" => "checks", "inputs" => [], "targets" => []}
      }

      %{tenant: tenant, call: call}
    end

    test "holds no body for it and records it skipped", %{tenant: tenant, call: call} do
      {_request, plain} = cascade(pipeline([], [call], tenant), %{request() | tenant_id: tenant})
      assert Runner.needs_phase?(plain, :response_body)

      {request, skipped} =
        cascade(pipeline([configure("skip")], [call], tenant), %{request() | tenant_id: tenant})

      refute Runner.needs_phase?(skipped, :response_body)
      refute Runner.holding_body_steps?(skipped, :response_body)
      assert BodyRewrite.pipelines_for(skipped, :response) == []

      {head, _body} = respond_with(skipped, request, 500, ~s({}))

      assert %{
               outcome: :skipped,
               summary: %{reason: "a Configuration step set response_check to skip"}
             } =
               Enum.find(all_outcomes(head), &(&1.id == "check-response"))
    end
  end
end
