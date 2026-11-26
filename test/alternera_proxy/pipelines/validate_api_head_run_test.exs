defmodule AlterneraProxy.Pipelines.ValidateApiHeadRunTest do
  @moduledoc """
  A Validate API definition step that checks the body runs twice
  (`checks_head: true`): in its side's head phase, at its place among the
  head steps, it checks what the head holds, and in the body phase the
  body, against the operation its head run found (`carry`). So a request
  whose head does not match fails before the Implementation's head steps
  run (Alternera Store F45: a cart lookup after the check answered 404
  where the check's 400 belonged). A Configuration step's `skip_head` or
  `skip_body` leaves one run out.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugin
  alias AlterneraProxy.Plugins.ValidateApi

  @definition %{
    "name" => "Shop",
    "revision" => 1,
    "base_path" => "",
    "operations" => [
      %{
        "method" => "POST",
        "path" => "/checkout/{cart_id}",
        "parameters" => [
          %{
            "in" => "path",
            "name" => "cart_id",
            "required" => true,
            "schema" => %{"type" => "string"}
          },
          %{
            "in" => "header",
            "name" => "Idempotency-Key",
            "required" => true,
            "schema" => %{"type" => "string"}
          }
        ],
        "request_body" => %{
          "required" => true,
          "content" => %{
            "application/json" => %{
              "type" => "object",
              "required" => ["payment_method_id"],
              "properties" => %{"payment_method_id" => %{"type" => "string"}}
            }
          }
        },
        "responses" => %{
          "200" => %{
            "content" => %{
              "application/json" => %{"type" => "object", "required" => ["order"]}
            },
            "headers" => []
          }
        }
      }
    ]
  }

  @good_body ~s({"payment_method_id":"pm-1"})

  defp check(settings \\ %{}),
    do: %{
      "id" => "check-request",
      "plugin" => "validate_api",
      "settings" => Map.merge(%{"api_definition" => @definition}, settings)
    }

  # A head step of the Implementation, as Checkout's cart lookup is: it
  # reads no body, so it runs in the head phase.
  @lookup %{
    "id" => "lookup",
    "plugin" => "set",
    "settings" => %{
      "values" => [%{"to" => %{"in" => "vars", "name" => "looked_up"}, "value" => "yes"}]
    }
  }

  @respond %{
    "id" => "answer",
    "plugin" => "respond",
    "settings" => %{
      "status" => 200,
      "body" => ~s({"order":1}),
      "content_type" => "application/json"
    }
  }

  defp configure(value, key \\ "request_check"),
    do: %{
      "id" => "settings",
      "plugin" => "configuration",
      "settings" => %{"plugins" => %{"validate_api" => %{key => value}}}
    }

  defp pipeline(sections) do
    Map.merge(
      %{id: "p", name: "p", priority: 100, continue: false},
      Runner.prepare(sections, %{tenant_id: "t", pipeline_id: "p"})
    )
  end

  defp checkout(before \\ [check()]),
    do: pipeline(%{before: before, implementation: [@lookup, @respond]})

  defp request(headers \\ %{"idempotency-key" => "k1"}, path \\ "/checkout/c1"),
    do: %{
      id: "exch-1",
      method: "POST",
      host: "h",
      url: "http://h" <> path,
      path: path,
      headers: Map.put(headers, "content-type", "application/json"),
      tenant_id: "t"
    }

  defp cascade(pipeline, request) do
    {next, applied, _continue?} = Runner.cascade_step(pipeline, request)
    Runner.finish_cascade(next, [applied])
  end

  defp body(applied, request, body),
    do:
      Runner.run_body(applied, :request_body, body, "application/json", Runner.exchange(request))

  defp outcome(result, id), do: Enum.find(List.flatten(result.outcomes), &(&1.id == id))

  test "the plugin runs a body step in its side's head phase too, head first" do
    assert Plugin.CallAdapter.flag(ValidateApi, :checks_head?, nil, nil)
    [step] = Runner.section_steps(pipeline(%{before: [check()]}), :request)
    assert step.needs == [:request, :request_body]

    # One that checks no body runs on the head alone.
    [head_only] = Runner.section_steps(pipeline(%{before: [check(%{"body" => false})]}), :request)
    assert head_only.needs == [:request]
  end

  describe "a head the check refuses" do
    test "fails before the Implementation's head steps run" do
      result = Runner.run_request(checkout(), request(%{}))

      assert result.status == :error
      assert %{type: "validation", status: 400, step_id: "check-request"} = result.error
      assert result.error.message =~ "idempotency-key"
      assert %{outcome: :failed} = outcome(result, "check-request")
      refute match?(%{outcome: :applied}, outcome(result, "lookup"))
      refute Map.has_key?(result.exchange.vars, "looked_up")
    end

    test "a path the definition does not have fails on the head with 404" do
      result = Runner.run_request(checkout(), request(%{}, "/missing"))
      assert %{type: "validation", status: 404} = result.error
      refute Map.has_key?(result.exchange.vars, "looked_up")
    end
  end

  describe "a head the check passes" do
    test "lets the head steps run, and the body is checked in the body phase" do
      result = Runner.run_request(checkout(), request())
      assert result.status == :cont
      assert %{outcome: :applied, summary: %{checked: "head"}} = outcome(result, "check-request")
      assert %{outcome: :applied} = outcome(result, "lookup")

      {request, applied} = cascade(checkout(), request())
      assert Runner.needs_phase?(applied, :request_body)

      bad = body(applied, request, ~s({"amount":1}))
      assert bad.status == :error
      assert %{type: "validation", status: 400} = bad.error
      assert bad.error.message =~ "payment_method_id"
      assert %{outcome: :failed} = outcome(bad, "check-request")

      good = body(applied, request, @good_body)
      assert good.status == :respond
      assert %{status: 200} = good.answer
      assert %{outcome: :applied, outputs: %{"valid" => true}} = outcome(good, "check-request")
    end

    test "the body run checks the operation the head run found" do
      {request, applied} = cascade(checkout(), request())

      # The path a later step might have rewritten is not looked up again.
      exchange = Runner.exchange(%{request | path: "/elsewhere", url: "http://h/elsewhere"})
      result = Runner.run_body(applied, :request_body, @good_body, "application/json", exchange)

      assert result.status == :respond

      assert %{outcome: :applied, summary: %{operation: "POST /checkout/{cart_id}"}} =
               outcome(result, "check-request")
    end
  end

  describe "on_invalid continue" do
    @targets [
      %{"output" => "valid", "to" => %{"in" => "vars", "name" => "valid"}},
      %{"output" => "errors", "to" => %{"in" => "vars", "name" => "errors"}}
    ]

    test "the head run writes nothing; the body run reports the head's errors with the body's" do
      continuing = checkout([check(%{"on_invalid" => "continue", "targets" => @targets})])
      head = Runner.run_request(continuing, request(%{}))
      assert head.status == :cont
      refute Map.has_key?(head.exchange.vars, "valid")

      assert %{outcome: :applied, summary: %{checked: "head", errors: 1}} =
               outcome(head, "check-request")

      {request, applied} = cascade(continuing, request(%{}))
      result = body(applied, request, ~s({"amount":1}))

      assert %{"valid" => false, "errors" => errors} = result.exchange.vars
      paths = Enum.map(errors, & &1["path"])
      assert Enum.any?(paths, &(&1 =~ "idempotency-key"))
      assert Enum.any?(paths, &String.starts_with?(&1, "body"))
    end
  end

  describe "a head run that fails and goes on" do
    @caught %{
      "id" => "caught",
      "plugin" => "set",
      "settings" => %{
        "values" => [%{"to" => %{"in" => "vars", "name" => "caught"}, "value" => "yes"}]
      }
    }

    defp failures(result, id),
      do:
        result.outcomes |> List.flatten() |> Enum.filter(&(&1.id == id and &1.outcome == :failed))

    test "in a Try: the catch runs once and the body run is left out" do
      trying =
        checkout([
          %{
            "id" => "t",
            "type" => "try",
            "steps" => [check()],
            "catches" => [%{"steps" => [@caught], "then" => "continue"}]
          }
        ])

      head = Runner.run_request(trying, request(%{}))
      assert head.status == :cont
      assert head.exchange.vars["caught"] == "yes"
      assert [_one] = failures(head, "check-request")

      {request, applied} = cascade(trying, request(%{}))
      result = body(applied, request, ~s({"amount":1}))
      assert result.status == :respond
      assert failures(result, "check-request") == []
    end

    test "under on_error continue: the step fails once, and the body run is left out" do
      continuing = checkout([Map.put(check(), "on_error", "continue")])

      head = Runner.run_request(continuing, request(%{}))
      assert head.status == :cont
      assert [_one] = failures(head, "check-request")

      {request, applied} = cascade(continuing, request(%{}))
      result = body(applied, request, ~s({"amount":1}))
      assert result.status == :respond
      assert failures(result, "check-request") == []
    end
  end

  describe "in On error, where a step runs in one phase" do
    test "the step checks the head alone and says the body was not checked" do
      handling =
        Map.put(pipeline(%{implementation: [@respond], on_error: [check(), @respond]}), :id, "p")

      error = Runner.Error.new("quota", "no", pipeline_id: "p")

      %{outcomes_by_handler: [{"p", outcomes}]} =
        Runner.handle_error([handling], error, :request, request(), Runner.exchange(request()))

      assert %{outcome: :applied, outputs: %{"valid" => true}, summary: summary} =
               Enum.find(List.flatten(outcomes), &(&1.id == "check-request"))

      assert summary.body_unchecked =~ "body was not checked"
    end
  end

  describe "a Configuration step" do
    test "skip_body checks the head alone and holds no body for the step" do
      upstream =
        pipeline(%{
          before: [configure("skip_body"), check()],
          implementation: [%{"id" => "up", "type" => "upstream"}]
        })

      {_request, applied} = cascade(upstream, request())
      refute Runner.needs_phase?(applied, :request_body)

      result = Runner.run_request(upstream, request(%{}))
      assert %{type: "validation", status: 400} = result.error
    end

    test "skip_head checks the body alone: a bad head goes on, a bad body fails" do
      before = [configure("skip_head"), check()]
      head = Runner.run_request(checkout(before), request(%{}))
      assert head.status == :cont

      assert %{outcome: :skipped, summary: %{left_out: "head", reason: reason}} =
               outcome(head, "check-request")

      assert reason == "a Configuration step set request_check to skip_head"
      assert %{outcome: :applied} = outcome(head, "lookup")

      {request, applied} = cascade(checkout(before), request(%{}))
      assert Runner.needs_phase?(applied, :request_body)
      assert body(applied, request, @good_body).status == :respond

      bad = body(applied, request, ~s({"amount":1}))
      assert %{type: "validation", status: 400} = bad.error
    end

    test "skip_head lets a path the definition does not have go on unchecked" do
      before = [configure("skip_head"), check()]
      {request, applied} = cascade(checkout(before), request(%{}, "/missing"))

      result = body(applied, request, @good_body)
      assert result.status == :respond

      assert %{outcome: :applied, summary: %{unchecked: _reason}} =
               outcome(result, "check-request")
    end

    test "the head and body skip values are a Configuration step's alone" do
      assert Plugin.part_skip_values(ValidateApi) == %{
               "request_check" => %{"skip_head" => :head, "skip_body" => :body},
               "response_check" => %{"skip_head" => :head, "skip_body" => :body}
             }

      settings = %{"direction" => "request", "api_definition" => "Shop"}

      for value <- ["skip_head", "skip_body"] do
        assert {:error, messages} =
                 Plugin.CallAdapter.init(ValidateApi, Map.put(settings, "request_check", value))

        assert Enum.any?(messages, &(&1 =~ "request_check"))
      end
    end
  end

  describe "the media type, the head's part of the body check" do
    defp typed(type, headers \\ %{"idempotency-key" => "k1"}),
      do: %{request(headers) | headers: Map.put(headers, "content-type", type)}

    defp failed_with(result, text) do
      assert %{type: "validation", status: 400, message: message} = result.error
      assert message =~ text
    end

    test "a Content-Type the operation does not list fails on the head, before the lookup" do
      result = Runner.run_request(checkout(), typed("text/plain"))

      failed_with(result, "no text/plain body")
      refute Map.has_key?(result.exchange.vars, "looked_up")
    end

    test "under skip_body too, though no body is checked" do
      before = [configure("skip_body"), check()]
      result = Runner.run_request(checkout(before), typed("text/plain"))

      failed_with(result, "no text/plain body")
      refute Map.has_key?(result.exchange.vars, "looked_up")
    end

    test "a listed type with parameters, any case, passes the head" do
      result = Runner.run_request(checkout(), typed("Application/JSON; charset=utf-8"))
      assert result.status == :cont
    end

    test "a head that declares no body (the door's has_body) is left to the body check" do
      before = [configure("skip_body"), check()]
      bodiless = Map.put(typed("text/plain"), :has_body, false)
      assert Runner.run_request(checkout(before), bodiless).status == :cont

      declared = Map.put(typed("text/plain"), :has_body, true)
      failed_with(Runner.run_request(checkout(before), declared), "no text/plain body")
    end

    test "an empty body (Content-Length 0) is left to the body check" do
      before = [configure("skip_body"), check()]
      headers = %{"idempotency-key" => "k1", "content-length" => "0"}
      assert Runner.run_request(checkout(before), typed("text/plain", headers)).status == :cont
    end

    test "under skip_head the body run checks it, as it checks the body" do
      before = [configure("skip_head"), check()]
      {request, applied} = cascade(checkout(before), typed("text/plain"))

      result = body(applied, request, @good_body)
      failed_with(result, "no text/plain body")
    end

    test "under on_invalid continue it is reported once, not by both runs" do
      continuing = checkout([check(%{"on_invalid" => "continue", "targets" => @targets})])
      {request, applied} = cascade(continuing, typed("text/plain"))
      result = body(applied, request, @good_body)

      assert %{"valid" => false, "errors" => errors} = result.exchange.vars
      assert [_once] = Enum.filter(errors, &(&1["message"] =~ "no text/plain body"))
    end
  end

  describe "a run a Configuration step left the other out of says so" do
    test "skip_body: checked the head, skipped the body, and why" do
      before = [configure("skip_body"), check()]
      result = Runner.run_request(checkout(before), request())

      assert %{outcome: :applied, outputs: %{"valid" => true}, summary: summary} =
               outcome(result, "check-request")

      assert %{checked: "head", left_out: "body", left_out_by: "request_check: skip_body"} =
               summary
    end

    test "skip_head: the body run checked the body, skipped the head, and why" do
      before = [configure("skip_head"), check()]
      {request, applied} = cascade(checkout(before), request(%{}))
      result = body(applied, request, @good_body)

      assert %{outcome: :applied, outputs: %{"valid" => true}, summary: summary} =
               outcome(result, "check-request")

      assert %{checked: "body", left_out: "head", left_out_by: "request_check: skip_head"} =
               summary
    end

    test "a full check carries no skip" do
      {request, applied} = cascade(checkout(), request())
      result = body(applied, request, @good_body)

      assert %{summary: summary} = outcome(result, "check-request")
      refute Map.has_key?(summary, :skipped)
    end
  end

  describe "in After" do
    @check_response %{
      "id" => "check-response",
      "plugin" => "validate_api",
      "settings" => %{"direction" => "response", "api_definition" => @definition}
    }

    defp responding(before \\ []),
      do:
        pipeline(%{
          before: before,
          implementation: [%{"id" => "up", "type" => "upstream"}],
          after: [@check_response]
        })

    defp response(status), do: %{status: status, headers: %{"content-type" => "application/json"}}

    test "a status the definition does not give fails on the response head" do
      {request, applied} = cascade(responding(), request())
      head = Runner.run_response(applied, response(500), Runner.exchange(request))

      assert head.status == :error
      assert %{type: "validation", status: 502} = head.error
      assert %{outcome: :failed} = outcome(head, "check-response")
    end

    test "the body is checked in the response body phase" do
      {request, applied} = cascade(responding(), request())
      head = Runner.run_response(applied, response(200), Runner.exchange(request))
      assert head.status == :cont
      assert %{outcome: :applied, summary: %{checked: "head"}} = outcome(head, "check-response")

      exchange = %{head.exchange | response: response(200)}
      bad = Runner.run_body(applied, :response_body, ~s({}), "application/json", exchange)
      assert %{type: "validation", status: 502} = bad.error

      good =
        Runner.run_body(applied, :response_body, ~s({"order":1}), "application/json", exchange)

      assert good.status == :cont
      assert %{outcome: :applied, outputs: %{"valid" => true}} = outcome(good, "check-response")
    end

    test "response_check skip_body: a Content-Type the definition does not give is 502" do
      {request, applied} =
        cascade(responding([configure("skip_body", "response_check")]), request())

      typed = %{status: 200, headers: %{"content-type" => "text/html"}}
      head = Runner.run_response(applied, typed, Runner.exchange(request))

      assert %{type: "validation", status: 502, message: message} = head.error
      assert message =~ "no text/html body"
    end

    test "response_check skip_body: the passing head says the body was skipped" do
      {request, applied} =
        cascade(responding([configure("skip_body", "response_check")]), request())

      head = Runner.run_response(applied, response(200), Runner.exchange(request))
      assert head.status == :cont

      assert %{outcome: :applied, summary: summary} = outcome(head, "check-response")

      assert %{checked: "head", left_out: "body", left_out_by: "response_check: skip_body"} =
               summary
    end

    test "a response head's media type is not checked for HEAD or an empty body" do
      {:ok, definition} = ValidateApi.Check.prepare(@definition)
      operation = ValidateApi.Check.operation(definition, "POST /checkout/{cart_id}")
      head_checks = MapSet.new(["status", "headers", "media_type"])
      html = %{"content-type" => ["text/html"]}

      check = fn method, headers ->
        ValidateApi.Check.response_errors(operation, head_checks, %{
          method: method,
          status: 200,
          headers: headers,
          body: nil
        })
      end

      assert [%{"path" => "header content-type", "message" => message}] = check.("POST", html)
      assert message =~ "no text/html body"
      assert check.("HEAD", html) == []
      assert check.("POST", Map.put(html, "content-length", ["0"])) == []

      # Statuses that have no body; the definition gives 200 only, so the
      # status check is left out here to reach the media type.
      media_only = MapSet.new(["media_type"])

      for status <- [100, 204, 304] do
        assert ValidateApi.Check.response_errors(operation, media_only, %{
                 method: "POST",
                 status: status,
                 headers: html,
                 body: nil
               }) == []
      end
    end

    test "a body without a Content-Type is reported at the header's path" do
      {:ok, definition} = ValidateApi.Check.prepare(@definition)
      operation = ValidateApi.Check.operation(definition, "POST /checkout/{cart_id}")

      assert [%{"path" => "header content-type", "message" => message}] =
               ValidateApi.Check.response_errors(operation, MapSet.new(["body"]), %{
                 method: "POST",
                 status: 200,
                 headers: %{},
                 body: ~s({"ok":true})
               })

      assert message == "the response has a body and no Content-Type"
    end

    test "response_check skip_body leaves the response body out" do
      {_request, applied} =
        cascade(responding([configure("skip_body", "response_check")]), request())

      refute Runner.needs_phase?(applied, :response_body)
      assert Runner.needs_phase?(applied, :response)
    end
  end
end
