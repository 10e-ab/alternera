defmodule AlterneraProxy.Pipelines.PreviewTest do
  @moduledoc """
  The editor's preview runs a pipeline, saved or not, against a recorded
  exchange with the code live traffic uses: whether it matches and why,
  the request and response before and after, the directives, every step's
  outcome, and the bodies under the tenant's gate and cap. Nothing is sent
  or written, and `mask/2` masks the result as the monitor would.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.Testing.ResponseDiffer

  setup do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    :ok
  end

  @tenant "00000000-0000-0000-0000-000000000000"

  defp exchange(attrs \\ %{}) do
    Map.merge(
      %{
        id: "019a0000-0000-7000-8000-000000000001",
        tenant_id: @tenant,
        method: "POST",
        url: "https://api.example.com/orders?page=2",
        request_headers: %{
          "content-type" => "application/json",
          "authorization" => "Bearer secret"
        },
        request_text_body: ~s({"qty":1}),
        request_body_size: 9,
        status_code: 200,
        response_headers: %{"server" => "nginx", "content-type" => "application/json"},
        response_text_body: ~s({"ok":true})
      },
      attrs
    )
  end

  defp pipeline(steps, attrs \\ %{}) do
    Map.merge(
      %{
        id: "p",
        name: "orders",
        tenant_id: @tenant,
        host_pattern: "api.example.com",
        conditions: [
          %{"type" => "method", "value" => "POST"},
          %{"type" => "path", "pattern" => "/orders", "operator" => "equals"}
        ]
      },
      steps |> List.flatten() |> PipelineFactory.sections_from()
    )
    |> Map.merge(attrs)
  end

  # The Rewrite and Transform steps for the two lists, split by type the
  # way the migration splits them; `pipeline/2` flattens them and puts each
  # in the section of its direction.
  defp transform(request, response \\ []) do
    PipelineFactory.side_steps("request", request) ++
      PipelineFactory.side_steps("response", response)
  end

  defp run(pipeline, exchange, opts \\ []),
    do:
      Preview.run(
        pipeline,
        exchange,
        Keyword.merge([body_transformations_enabled: true, body_cap: 1_000], opts)
      )

  test "a match reports each condition and the request before and after" do
    result =
      run(
        pipeline([
          transform(
            [%{"type" => "headers", "set" => %{"X-Env" => "staging"}}],
            [%{"type" => "headers", "remove" => ["Server"]}]
          )
        ]),
        exchange()
      )

    assert %{matched?: true, host?: true, conditions: [%{holds?: true}, %{holds?: true}]} =
             result.match

    assert result.request.before.url == "https://api.example.com/orders?page=2"
    refute Map.has_key?(result.request.before.headers, "X-Env")
    assert result.request.after.headers["X-Env"] == "staging"

    # The response Rewrite step sits in On send, so the request phase
    # does not list it.
    assert [%{path: "on_receive/0", plugin: "rewrite", outcome: :applied}] =
             result.request_outcomes
  end

  test "a miss names the condition that fails, and the steps still show their effect" do
    result =
      run(
        pipeline([transform([%{"type" => "headers", "set" => %{"X-A" => "1"}}])], %{
          conditions: [
            %{"type" => "method", "value" => "GET"},
            %{"type" => "path", "pattern" => "/orders", "operator" => "equals"}
          ]
        }),
        exchange()
      )

    assert %{matched?: false, host?: true, conditions: [%{holds?: false}, %{holds?: true}]} =
             result.match

    assert result.request.after.headers["X-A"] == "1"
  end

  test "a host the pattern does not name is a miss" do
    result = run(pipeline([], %{host_pattern: "other.example.com"}), exchange())
    assert %{matched?: false, host?: false} = result.match
  end

  test "a body condition sees the recorded request body" do
    condition = %{"type" => "request_body", "operator" => "contains", "value" => "qty"}
    result = run(pipeline([], %{conditions: [condition]}), exchange())
    assert result.match.matched?
  end

  test "a rewritten path and query show in the URL after" do
    rewrite = %{"type" => "path", "action" => "prefix", "value" => "/v2"}
    result = run(pipeline([transform([rewrite])]), exchange())
    assert result.request.after.url == "https://api.example.com/v2/orders?page=2"
  end

  test "Configuration steps report the directives they would set" do
    configuration = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 30_000}}
    result = run(pipeline([configuration]), exchange())
    assert result.directives == %{timeout_ms: 30_000}
  end

  test "the response head before and after" do
    result =
      run(pipeline([transform([], [%{"type" => "headers", "remove" => ["server"]}])]), exchange())

    assert result.response.before.headers["server"] == "nginx"
    refute Map.has_key?(result.response.after.headers, "server")
    assert result.response.before.status == 200
    assert [%{outcome: :applied}] = result.response.outcomes
  end

  test "an exchange without a response has no response preview" do
    assert run(pipeline([]), exchange(%{status_code: nil})).response == nil
  end

  # An answer on the request side is the pipeline's own: its response side
  # does not run on it (only the pipelines outside it would, FR-016).
  test "a request answered by Respond: the response is the answer, not the recorded response" do
    respond = %{
      "plugin" => "respond",
      "settings" => %{"status" => 201, "body" => "hi", "content_type" => "text/plain"}
    }

    send_steps =
      transform([], [
        %{"type" => "headers", "set" => %{"X-Seen" => "1"}},
        %{"type" => "body", "action" => "append", "value" => "!"}
      ])

    result = run(pipeline([send_steps], %{on_receive: [respond]}), exchange())

    assert result.request_stop.status == :respond
    assert result.response.before.status == 201
    assert result.response.before.headers == %{"Content-Type" => "text/plain"}
    refute Map.has_key?(result.response.after.headers, "X-Seen")
    refute Map.has_key?(result.response.after.headers, "server")
    assert result.response.outcomes == []
    assert %{before: "hi", after: "hi"} = result.bodies.response
  end

  test "an answer on an exchange with no recorded response still previews the response" do
    respond = %{"plugin" => "respond", "settings" => %{"status" => 204, "body" => ""}}
    result = run(pipeline([], %{on_receive: [respond]}), exchange(%{status_code: nil}))

    assert result.response.before.status == 204
  end

  test "a failure nothing answered previews the fail-closed 500, with no On send" do
    fail = %{"plugin" => "fail", "settings" => %{"type" => "blocked", "message" => "no"}}
    send_steps = transform([], [%{"type" => "headers", "set" => %{"X-Seen" => "1"}}])

    result = run(pipeline([send_steps], %{on_receive: [fail]}), exchange())

    assert result.request_stop.status == :error
    assert result.response.before.status == 500
    assert result.response.after == result.response.before
    assert result.response.outcomes == []
    assert %{answer?: true, changed?: false, outcomes: [], before: body} = result.bodies.response
    assert body != ""
  end

  test "an answer no response body step runs on shows its body as it is" do
    respond = %{
      "plugin" => "respond",
      "settings" => %{
        "status" => 400,
        "body" => ~s({"error":"bad"}),
        "content_type" => "application/json"
      }
    }

    result = run(pipeline([], %{on_receive: [respond]}), exchange())

    assert result.response.before.status == 400

    assert %{answer?: true, before: ~s({"error":"bad"}), after: ~s({"error":"bad"})} =
             result.bodies.response
  end

  test "an On error answer to an upstream failure shows its recorded body" do
    body = ~s({"upstream":"down"})

    answered =
      exchange(%{
        status_code: 503,
        answered_by: "pipeline",
        termination: :upstream_aborted,
        response_text_body: body
      })

    result = run(pipeline([]), answered)
    assert %{answer?: true, before: ^body, after: ^body} = result.bodies.response

    # An upstream's own response, or a failure no pipeline answered, has no
    # answer to show without a response body step.
    assert result_body(run(pipeline([]), exchange())) == nil

    unanswered = exchange(%{status_code: 502, termination: :upstream_aborted})
    assert result_body(run(pipeline([]), unanswered)) == nil
  end

  defp result_body(result), do: result.bodies.response

  test "a Transform's content type goes into the head after the body phase" do
    replace = %{
      "plugin" => "transform",
      "settings" => %{
        "actions" => [%{"action" => "replace", "value" => "<ok/>"}],
        "content_type" => "application/xml"
      }
    }

    result = run(pipeline([], %{on_send: [replace]}), exchange())

    assert result.response.after.headers["content-type"] == "application/xml"
    assert "content-type" in result.response.changed.headers
    assert %{after: "<ok/>", content_type_after: "application/xml"} = result.bodies.response
  end

  test "step_content_type/4 is the side's head's, or the last body step's" do
    opts = [body_transformations_enabled: true, body_cap: 1_000]

    assert Preview.step_content_type(pipeline([]), exchange(), :request, opts) ==
             "application/json"

    assert Preview.step_content_type(pipeline([]), exchange(), :response, opts) ==
             "application/json"

    csv = %{
      "plugin" => "transform",
      "settings" => %{
        "actions" => [%{"action" => "replace", "value" => "a,b"}],
        "content_type" => "text/csv"
      }
    }

    assert Preview.step_content_type(pipeline([], %{on_send: [csv]}), exchange(), :response, opts) ==
             "text/csv"

    # The step does not run on traffic with body transformations off, so
    # the head's content type stands.
    assert Preview.step_content_type(pipeline([], %{on_send: [csv]}), exchange(), :response,
             body_transformations_enabled: false
           ) == "application/json"

    assert Preview.step_content_type(
             pipeline([]),
             exchange(%{response_headers: %{}}),
             :response,
             opts
           ) ==
             nil
  end

  describe "a response step that answers or fails" do
    @answer %{
      "plugin" => "respond",
      "settings" => %{
        "status" => 504,
        "body" => ~s({"error":"test"}),
        "content_type" => "application/json"
      }
    }
    @append %{
      "plugin" => "transform",
      "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
    }
    @deny %{
      "plugin" => "fail",
      "settings" => %{"type" => "denied", "message" => "no entry", "status" => 403}
    }

    test "a Respond in On send replaces the upstream's response, and no body step runs" do
      result = run(pipeline([], %{on_send: [@answer, @append]}), exchange())

      assert result.response.before.status == 200
      assert result.response.after.status == 504
      assert result.response.changed.status
      assert result.response.after.headers == %{"Content-Type" => "application/json"}
      refute Map.has_key?(result.response.after.headers, "server")
      assert %{status: :respond, answer: %{status: 504}} = result.response.stop
      assert [%{outcome: :responded}] = result.response.outcomes

      assert %{
               answer?: true,
               after: ~s({"error":"test"}),
               outcomes: [],
               content_type: "application/json"
             } = result.bodies.response
    end

    test "a failure in the response body phase that On error answers shows the answer" do
      result = run(pipeline([], %{on_send: [@append, @deny], on_error: [@answer]}), exchange())

      assert result.response.stop == nil
      assert result.response.after.status == 504
      assert result.response.changed.status

      assert %{answer?: true, after: ~s({"error":"test"}), outcomes: outcomes, stop: stop} =
               result.bodies.response

      assert Enum.map(outcomes, & &1.outcome) == [:applied, :failed, :responded]
      assert %{status: :respond, answer: %{status: 504}} = stop
    end

    test "a failure on the response nothing answered previews the fail-closed answer" do
      result = run(pipeline([], %{on_send: [@deny, @append]}), exchange())

      # A Fail step's status and message are the client's (spec 065, D1);
      # a preview names its request "preview".
      assert result.response.stop.status == :error
      assert result.response.after.status == 403
      assert %{answer?: true, after: body, outcomes: []} = result.bodies.response

      assert %{
               "error" => %{
                 "code" => "denied",
                 "message" => "no entry",
                 "innererror" => %{"request_id" => "preview"}
               }
             } = Jason.decode!(body)
    end

    test "the fail-closed answer of an XML response is XML, as live traffic sends it" do
      xml = %{
        response_headers: %{"content-type" => "application/xml"},
        response_text_body: "<ok/>"
      }

      for steps <- [[@deny, @append], [@append, @deny]] do
        result = run(pipeline([], %{on_send: steps}), exchange(xml))

        assert result.response.after.status == 403
        assert result.response.after.headers["Content-Type"] == "application/xml"

        assert %{answer?: true, after: body} = result.bodies.response
        assert body =~ "<code>denied</code><message>no entry</message>"
      end
    end

    test "a failure in the response body phase nothing answered previews the answer too" do
      result = run(pipeline([], %{on_send: [@append, @deny]}), exchange())

      assert result.response.stop == nil
      assert result.response.after.status == 403

      assert %{answer?: true, after: body, outcomes: outcomes, stop: stop} =
               result.bodies.response

      assert body =~ ~s({"error":{"code":")
      assert Enum.map(outcomes, & &1.outcome) == [:applied, :failed]
      assert stop.status == :error
    end

    test "an answer with no body shows its head and no body" do
      respond = %{"plugin" => "respond", "settings" => %{"status" => 204, "body" => ""}}
      result = run(pipeline([], %{on_send: [respond, @append]}), exchange())

      assert result.response.after.status == 204
      assert result.bodies.response == nil
    end
  end

  describe "a Respond after a body step with no body to run on" do
    setup do
      tenant = "tenant-#{System.unique_integer([:positive])}"
      on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)
      %{tenant: tenant}
    end

    @respond %{
      "plugin" => "respond",
      "settings" => %{"status" => 200, "body" => "answered", "content_type" => "text/plain"}
    }

    test "after a Call, on an exchange with no recorded request body, it answers", %{
      tenant: tenant
    } do
      # A callee as the cache holds it: its steps as its own Implementation
      # (a Call runs those and would skip a pivot).
      callee = %{
        id: "callee",
        name: "callee",
        tenant_id: tenant,
        before: [],
        after: [],
        implementation: [
          %{
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [%{"type" => "headers", "set" => %{"X-Called" => "yes"}}]
            }
          }
        ],
        on_error: []
      }

      :ets.insert(:pipelines_cache, {{tenant, :pipelines}, [callee]})
      call = %{"plugin" => "call", "settings" => %{"pipeline_id" => "callee"}}

      result =
        run(
          pipeline([], %{tenant_id: tenant, on_receive: [call, @respond]}),
          exchange(%{
            tenant_id: tenant,
            method: "GET",
            request_text_body: nil,
            request_body_size: 0
          })
        )

      assert %{unheld: _reason, outcomes: outcomes} = result.bodies.request
      assert Enum.any?(outcomes, &(&1.outcome == :responded))
      assert %{status: :respond, answer: %{status: 200}} = result.request_stop
      assert result.response.before.status == 200
      assert %{answer?: true, before: "answered"} = result.bodies.response
    end

    test "with body transformations off and Bypass it answers too" do
      append = %{
        "plugin" => "transform",
        "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
      }

      result =
        run(pipeline([], %{on_receive: [append, @respond], over_limit: "bypass"}), exchange(),
          body_transformations_enabled: false
        )

      assert %{unheld: "body transformations are off" <> _, outcomes: [skipped, responded]} =
               result.bodies.request

      assert skipped.outcome == :skipped
      assert responded.outcome == :responded
      assert result.request_stop.status == :respond
    end
  end

  test "body steps run on the recorded bodies" do
    set = %{"type" => "body", "action" => "json_set", "field" => "qty", "value" => "2"}
    append = %{"type" => "body", "action" => "append", "value" => "!"}
    result = run(pipeline([transform([set], [append])]), exchange())

    assert %{before: ~s({"qty":1}), after: ~s({"qty":2})} = result.bodies.request
    assert %{before: ~s({"ok":true}), after: ~s({"ok":true}!)} = result.bodies.response
  end

  test "a Script step gets the side's content type and rewrites a text body as text" do
    script = fn direction ->
      %{
        "plugin" => "script",
        "settings" => %{
          "direction" => direction,
          "source" =>
            "local m = #{if direction == "request", do: "req", else: "res"}\n" <>
              "return string.upper(m.body) .. '|' .. tostring(m.content_type)"
        }
      }
    end

    text =
      exchange(%{
        request_headers: %{"Content-Type" => "application/x-www-form-urlencoded"},
        request_text_body: "a=1",
        response_headers: %{"content-type" => "text/plain"},
        response_text_body: "hello"
      })

    result = run(pipeline([script.("request"), script.("response")]), text)

    assert %{after: "A=1|application/x-www-form-urlencoded", changed?: true} =
             result.bodies.request

    assert %{
             before: "hello",
             after: "HELLO|text/plain",
             content_type: "text/plain",
             changed?: true
           } = result.bodies.response

    # The panel diffs it as text, line by line.
    diff =
      ResponseDiffer.diff_bodies(
        result.bodies.response.before,
        result.bodies.response.after,
        "text/plain"
      )

    assert diff =~ "- hello"
    assert diff =~ "+ HELLO|text/plain"

    assert Preview.step_input(pipeline([script.("response")]), text, :response,
             body_transformations_enabled: true,
             body_cap: 1_000
           ) == {:ok, "HELLO|text/plain", "text/plain"}
  end

  test "a content type a body step sets shows in the head after, and in step_input" do
    script = fn direction, source ->
      %{"plugin" => "script", "settings" => %{"direction" => direction, "source" => source}}
    end

    text =
      exchange(%{
        request_headers: %{"Content-Type" => "text/plain"},
        request_text_body: "a",
        response_headers: %{"content-type" => "text/csv"},
        response_text_body: "x,1"
      })

    pipeline =
      pipeline([
        script.("request", ~s|return json.encode(arr(req.body)), "application/json"|),
        script.("response", ~s|return res.body, "application/csv"|),
        # The next step's context has the type the step before it set.
        script.("response", ~s{return res.body .. "|" .. res.content_type})
      ])

    result = run(pipeline, text)

    assert %{after: ~s(["a"]), content_type: "text/plain", content_type_after: "application/json"} =
             result.bodies.request

    assert result.request.after.headers["Content-Type"] == "application/json"
    assert "Content-Type" in result.request.changed.headers

    assert %{after: "x,1|application/csv", content_type_after: "application/csv"} =
             result.bodies.response

    assert result.response.after.headers["content-type"] == "application/csv"
    assert "content-type" in result.response.changed.headers

    opts = [body_transformations_enabled: true, body_cap: 1_000]

    assert Preview.step_input(pipeline, text, :response, opts) ==
             {:ok, "x,1|application/csv", "application/csv"}

    assert Preview.step_input(pipeline([]), text, :response, opts) == {:ok, "x,1", "text/csv"}
  end

  test "no body step, no body preview; the tenant's gate and cap apply" do
    append = %{"type" => "body", "action" => "append", "value" => "!"}

    assert run(pipeline([transform([])]), exchange()).bodies == %{request: nil, response: nil}

    bypassing = pipeline([transform([append])], %{over_limit: "bypass"})

    assert {:skipped, "body transformations are off" <> _} =
             run(bypassing, exchange(), body_transformations_enabled: false).bodies.request

    assert {:skipped, reason} = run(bypassing, exchange(), body_cap: 4).bodies.request

    assert reason =~ "cap"
  end

  test "a body no body step runs on is passed through, for the editor to show" do
    result = run(pipeline([transform([])]), exchange())

    assert result.passed == %{
             request: %{body: ~s({"qty":1}), content_type: "application/json"},
             response: %{body: ~s({"ok":true}), content_type: "application/json"}
           }

    # A body a step ran on is the body result's, not passed through.
    append = %{"type" => "body", "action" => "append", "value" => "!"}
    ran = run(pipeline([transform([append])]), exchange())

    assert ran.passed.request == nil
    assert ran.passed.response == %{body: ~s({"ok":true}), content_type: "application/json"}
  end

  test "an empty response body is passed as empty; a request without one, not at all" do
    json = "application/json"
    empty = exchange(%{response_text_body: nil, response_body_size: 0})

    assert run(pipeline([transform([])]), empty).passed.response == %{
             body: "",
             content_type: json
           }

    # Eight bytes of deflate decoded to nothing: still an empty body.
    decoded_empty =
      exchange(%{
        response_headers: %{"content-type" => json, "content-encoding" => "deflate"},
        response_text_body: nil,
        response_body_size: 8,
        response_body_decompressed: true
      })

    assert run(pipeline([transform([])]), decoded_empty).passed.response ==
             %{body: "", content_type: json}

    get = exchange(%{method: "GET", request_text_body: nil, request_body_size: 0})
    assert run(pipeline([transform([])]), get).passed.request == nil

    assert run(pipeline([transform([])]), exchange(%{status_code: nil})).passed.response == nil
  end

  test "a body that cannot be read is said so" do
    # Nine bytes crossed and none were kept.
    none = run(pipeline([transform([])]), exchange(%{request_text_body: nil}))
    assert none.passed.request == %{unavailable: "the exchange has no recorded body"}

    compressed =
      exchange(%{
        response_headers: %{"content-encoding" => "gzip"},
        response_text_body: nil,
        response_binary_body: <<31, 139, 8>>,
        response_body_size: 3,
        response_body_decompressed: false
      })

    assert run(pipeline([transform([])]), compressed).passed.response ==
             %{unavailable: "the body is stored compressed"}
  end

  test "a passed body is masked by mask/2 and left out of external/1" do
    secret = ~s({"password":"hunter2"})
    result = run(pipeline([transform([])]), exchange(%{request_text_body: secret}))

    masked = Preview.mask(result, @tenant)

    assert masked.passed.request.body == DataMasker.shown_body(secret, @tenant, @tenant)
    refute Map.has_key?(Preview.external(masked), :passed)
  end

  test "a body stored compressed or not stored is reported, not guessed at" do
    append = %{"type" => "body", "action" => "append", "value" => "!"}

    compressed =
      exchange(%{
        response_headers: %{"content-encoding" => "gzip"},
        response_text_body: nil,
        response_binary_body: <<31, 139, 8>>,
        response_body_size: 3,
        response_body_decompressed: false
      })

    assert {:skipped, "the body is stored compressed"} =
             run(pipeline([transform([], [append])]), compressed).bodies.response

    assert {:skipped, "the exchange has no recorded body"} =
             run(pipeline([transform([append])]), exchange(%{request_text_body: nil})).bodies.request
  end

  # A body traffic would not hold is not held in the preview either
  # (`BodyRewrite.unheld/5`, spec 064): a pipeline whose Over the limit is
  # Refuse (the default) fails its body step, one set to Bypass skips it.
  describe "a body traffic would not hold" do
    @grow %{"type" => "body", "action" => "append", "value" => "!"}

    test "body transformations off: a refusing pipeline's body step fails body_unavailable" do
      result =
        run(pipeline([transform([], [@grow])]), exchange(), body_transformations_enabled: false)

      assert %{stop: %{status: :error, error: error}} = result.bodies.response
      assert error.type == "body_unavailable"
      assert error.message == "body transformations are off for this tenant"
    end

    test "body transformations off: a bypassing pipeline's body step is skipped" do
      bypassing = pipeline([transform([], [@grow])], %{over_limit: "bypass"})

      assert {:skipped, "body transformations are off for this tenant"} =
               run(bypassing, exchange(), body_transformations_enabled: false).bodies.response
    end

    test "a recorded 206 or event stream fails body_unavailable" do
      for attrs <- [
            %{status_code: 206},
            %{response_headers: %{"content-type" => "text/event-stream"}}
          ] do
        result = run(pipeline([transform([], [@grow])]), exchange(attrs))

        assert %{stop: %{error: %{type: "body_unavailable"}}} = result.bodies.response
      end
    end

    test "a body over the tenant's cap fails body_too_large in a refusing pipeline" do
      big = exchange(%{response_text_body: String.duplicate("a", 50)})
      result = run(pipeline([transform([], [@grow])]), big, body_cap: 10)

      assert %{stop: %{error: %{type: "body_too_large", status: 502}}} = result.bodies.response
    end

    test "a request without a body is not refused" do
      get = exchange(%{request_text_body: nil, request_body_size: 0})

      assert {:skipped, "request has no body"} =
               run(pipeline([transform([@grow])]), get, body_transformations_enabled: false).bodies.request
    end
  end

  # The hold live traffic takes (`BodyRewrite.hold_cap/3`): a pipeline's
  # `body_max_bytes` above the tenant's cap raises it, and over that limit
  # a refusing pipeline fails its body steps with `body_too_large`.
  describe "a pipeline's body limit" do
    @append %{"type" => "body", "action" => "append", "value" => "!"}

    defp sized(side, size) do
      body = String.duplicate("a", size)

      case side do
        :request -> exchange(%{request_text_body: body, request_body_size: size})
        :response -> exchange(%{response_text_body: body})
      end
    end

    test "one above the tenant's cap holds a body between the two" do
      result =
        run(pipeline([transform([@append])], %{body_max_bytes: 100}), sized(:request, 50),
          body_cap: 10
        )

      assert %{after: after_body, changed?: true} = result.bodies.request
      assert after_body == String.duplicate("a", 50) <> "!"
    end

    test "one below the tenant's cap leaves the tenant's" do
      limited = pipeline([transform([@append])], %{body_max_bytes: 5, over_limit: "bypass"})

      assert {:skipped, reason} = run(limited, sized(:request, 50), body_cap: 10).bodies.request
      assert reason == "the recorded body is over the 10-byte cap"
    end

    test "over a bypassing pipeline's limit the body is skipped, named by the limit" do
      limited = pipeline([transform([@append])], %{body_max_bytes: 100, over_limit: "bypass"})

      assert {:skipped, "the recorded body is over the pipeline's 100-byte limit"} =
               run(limited, sized(:request, 200), body_cap: 10).bodies.request

      assert {:error, "the recorded body is over the pipeline's 100-byte limit"} =
               Preview.step_input(limited, sized(:request, 200), :request,
                 body_transformations_enabled: true,
                 body_cap: 10
               )
    end

    test "over a refusing pipeline's limit a request body step fails body_too_large: 413" do
      result =
        run(pipeline([transform([@append])], %{body_max_bytes: 100}), sized(:request, 200),
          body_cap: 10
        )

      assert %{
               unheld: "the recorded body is over the pipeline's 100-byte limit",
               outcomes: [step]
             } =
               result.bodies.request

      assert step.outcome == :failed
      assert %{status: :error, error: %{type: "body_too_large"}} = result.request_stop
      assert result.response.after.status == 413
    end

    test "over a refusing pipeline's limit a response body step fails body_too_large: 502" do
      result =
        run(pipeline([transform([], [@append])], %{body_max_bytes: 100}), sized(:response, 200),
          body_cap: 10
        )

      # The refusal ends the exchange as traffic serves it: the fail-closed
      # answer replaces the recorded response.
      assert %{answer?: true, outcomes: [step], stop: stop} = result.bodies.response
      assert %{outcome: :failed, error_type: "body_too_large"} = step
      assert %{status: :error, error: %{type: "body_too_large", status: 502}} = stop
      assert result.response.after.status == 502
    end

    # The preview holds the body in memory, so no limit (0) is bounded at
    # `Defaults.in_memory_hold_max_bytes/0` (16 MiB): under it the body is
    # held, over it shown as not held, never refused.
    test "no limit (0) holds a body over the tenant's cap" do
      result =
        run(pipeline([transform([@append])], %{body_max_bytes: 0}), sized(:request, 50),
          body_cap: 10
        )

      assert %{after: after_body, changed?: true} = result.bodies.request
      assert after_body == String.duplicate("a", 50) <> "!"
    end

    test "no limit (0) shows a body over 16 MiB as not held, never refused" do
      bound = Defaults.in_memory_hold_max_bytes()

      result =
        run(pipeline([transform([@append])], %{body_max_bytes: 0}), sized(:request, bound + 1),
          body_cap: 10
        )

      assert {:skipped, reason} = result.bodies.request
      assert reason == "the recorded body is over the preview's #{bound}-byte bound"
      assert result.request_stop == nil
    end

    test "with Bypass, a rewritten body over the pipeline's limit is skipped, named by the limit" do
      bypassing = pipeline([transform([@append])], %{body_max_bytes: 100, over_limit: "bypass"})

      assert {:skipped, "the rewritten body would be over the pipeline's 100-byte limit"} =
               run(bypassing, sized(:request, 100), body_cap: 10).bodies.request
    end

    test "with Refuse, the step that leaves a body over the limit fails body_too_large" do
      result =
        run(pipeline([transform([@append])], %{body_max_bytes: 100}), sized(:request, 100),
          body_cap: 10
        )

      assert %{stop: %{error: %{type: "body_too_large", status: 413}}} = result.bodies.request
    end
  end

  describe "the recorded body" do
    @append %{"type" => "body", "action" => "append", "value" => "!"}

    test "one recorded only in part is skipped, not previewed as if whole" do
      truncated =
        exchange(%{request_storage_type: :inline_text, request_is_truncated: true})

      assert {:skipped, reason} =
               run(pipeline([transform([@append])]), truncated).bodies.request

      assert reason =~ "recorded only in part"
    end

    test "one stored as bytes is read from the binary column" do
      binary =
        exchange(%{
          request_storage_type: :inline_binary,
          request_text_body: nil,
          request_binary_body: <<0, 1, 2>>
        })

      assert %{before: <<0, 1, 2>>, after: <<0, 1, 2, "!">>} =
               run(pipeline([transform([@append])]), binary).bodies.request
    end

    test "a body file is read only inside the exchange's tenant storage" do
      other = Ecto.UUID.generate()
      dir = Path.join([AlterneraProxy.BodyStorage.storage_root(), "tenants", other])
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      path = Path.join(dir, "body.json")
      File.write!(path, ~s({"qty":1}))

      on_file = fn tenant_id ->
        exchange(%{
          tenant_id: tenant_id,
          request_storage_type: :file,
          request_text_body: nil,
          request_body_file_path: path
        })
      end

      assert %{before: ~s({"qty":1})} =
               run(pipeline([transform([@append])], %{tenant_id: other}), on_file.(other)).bodies.request

      # The same file, on an exchange of another tenant, is refused.
      assert {:skipped, "the body could not be read"} =
               run(pipeline([transform([@append])]), on_file.(@tenant)).bodies.request
    end
  end

  test "a step whose plugin is not installed is unavailable, as on live traffic" do
    bad = %{"plugin" => "nope", "settings" => %{}}
    result = run(pipeline([bad]), exchange())
    assert [%{outcome: :unavailable}] = result.request_outcomes
  end

  test "mask/2 masks headers, query values and bodies as the monitor does; :unmasked leaves them" do
    result =
      run(pipeline([transform([%{"type" => "headers", "set" => %{"X-A" => "1"}}])]), exchange())

    masked = Preview.mask(result, @tenant)

    assert masked.request.before.headers ==
             DataMasker.mask_headers(result.request.before.headers, @tenant)

    assert masked.request.after.headers ==
             DataMasker.mask_headers(result.request.after.headers, @tenant)

    # `played` (the run step's raw call) is never shown: mask/2 drops it.
    assert Preview.mask(result, :unmasked) == Map.delete(result, :played)
  end

  test "an exchange a pipeline changed is previewed from the head as the client sent it" do
    original = %{
      "method" => "POST",
      "url" => "https://api.example.com/orders?page=2",
      "headers" => %{"content-type" => "application/json"}
    }

    forwarded =
      exchange(%{
        request_headers: %{"content-type" => "application/json", "x-env" => "staging"},
        original_request: original
      })

    result =
      run(
        pipeline([transform([%{"type" => "headers", "set" => %{"X-Env" => "staging"}}])]),
        forwarded
      )

    refute Map.has_key?(result.request.before.headers, "x-env")
    assert result.request.after.headers["X-Env"] == "staging"
  end

  test "a response a step changed is previewed from the upstream's headers" do
    returned =
      exchange(%{
        response_headers: %{"content-type" => "application/json", "x-env" => "staging"},
        original_response: %{"headers" => %{"content-type" => "application/json"}}
      })

    result =
      run(
        pipeline(transform([], [%{"type" => "headers", "set" => %{"X-Env" => "staging"}}])),
        returned
      )

    refute Map.has_key?(result.response.before.headers, "x-env")
    assert result.response.after.headers["X-Env"] == "staging"
  end

  test "a host rewrite with a port shows the port once in the URL after" do
    rewrite = %{"type" => "rewrite_host", "target_host" => "localhost:8114"}

    steps = [
      %{"plugin" => "rewrite", "settings" => %{"direction" => "request", "rewrites" => [rewrite]}}
    ]

    result = run(pipeline(steps), exchange())

    assert result.request.after.url == "https://localhost:8114/orders?page=2"
  end
end
