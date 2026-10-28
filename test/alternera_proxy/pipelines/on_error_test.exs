defmodule AlterneraProxy.Pipelines.OnErrorTest do
  @moduledoc """
  An error no `try` caught runs an On error section: the failing
  pipeline's, else the nearest earlier applied pipeline's (reverse cascade
  order). It runs in the phase the error happened in, with the error
  readable; a Respond there answers, no answer or a failure inside it
  fails closed. Upstream failures reach it too, from the last applied
  pipeline backwards (`Runner.upstream_failure/5`).
  """
  # async: false — one test asserts on a log line, which needs the Runner's
  # module log level raised, and that level is global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Error

  @request %{
    method: "GET",
    host: "h",
    url: "http://h/",
    path: "/orders",
    headers: %{},
    id: "exch-1"
  }

  # `continue: true` in `extra` goes into the map `Runner.prepare/2` reads,
  # which makes a Continue pivot of it; the cascade reads the pivot.
  defp pipeline(id, sections, extra \\ %{}) do
    {continue, extra} = Map.pop(extra, :continue, false)
    sections = Map.put(sections, :continue, continue)

    %{id: id, name: id, tenant_id: "t", priority: 100}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: "t", pipeline_id: id, pipeline_name: id}))
    |> Map.merge(extra)
  end

  defp set(name, value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp fail(type, extra \\ %{}),
    do: %{
      "plugin" => "fail",
      "settings" => Map.merge(%{"type" => type, "message" => "boom on ${path}"}, extra)
    }

  defp respond(status, body \\ "handled"),
    do: %{
      "plugin" => "respond",
      "settings" => %{"status" => status, "body" => body, "content_type" => "application/json"}
    }

  # The cascade as the evaluator runs it.
  defp cascade(pipelines, request \\ @request) do
    {request, applied} =
      Enum.reduce_while(pipelines, {request, []}, fn pipeline, {request, applied} ->
        {next, one, continue?} = Runner.cascade_step(pipeline, request)
        acc = {next, applied ++ [one]}
        if continue?, do: {:cont, acc}, else: {:halt, acc}
      end)

    Runner.finish_cascade(request, applied)
  end

  test "an uncaught request-phase error runs the failing pipeline's On error, which answers" do
    p =
      pipeline("route", %{
        on_receive: [fail("not_found", %{"status" => 404})],
        on_error: [
          respond("${error.status}", ~s({"error":"${error.type}","message":"${error.message}"}))
        ]
      })

    {request, [applied]} = cascade([p])

    assert %{
             status: :respond,
             answer: answer,
             handled_by: "route",
             error: %Error{type: "not_found"}
           } = request.pipeline_result

    assert answer.status == 404
    assert answer.body == ~s({"error":"not_found","message":"boom on /orders"})
    assert answer.content_type == "application/json"

    assert Enum.any?(
             applied.step_outcomes,
             &match?(%{section: :on_error, outcome: :responded}, &1)
           )
  end

  test "the stop names On error's answering step, the error the failing one" do
    p =
      pipeline("route", %{
        on_receive: [Map.put(fail("not_found", %{"status" => 404}), "id", "not-found")],
        on_error: [Map.put(respond("${error.status}"), "id", "answer-error")]
      })

    {request, _applied} = cascade([p])

    assert %{
             status: :respond,
             step_id: "answer-error",
             error: %Error{step_id: "not-found"}
           } = request.pipeline_result
  end

  test "without one, the nearest earlier applied pipeline's On error runs (middleware)" do
    middleware =
      pipeline(
        "middleware",
        %{on_receive: [set("X-Mw", "1")], on_error: [respond(500, "from middleware")]},
        %{continue: true}
      )

    other =
      pipeline(
        "other",
        %{on_receive: [set("X-Other", "1")], on_error: [respond(501, "from other")]},
        %{continue: true}
      )

    route = pipeline("route", %{on_receive: [fail("failed")]})

    {request, _applied} = cascade([middleware, other, route])

    assert %{status: :respond, answer: %{status: 501}, handled_by: "other"} =
             request.pipeline_result

    {request, _applied} = cascade([middleware, route])

    assert %{status: :respond, answer: %{status: 500}, handled_by: "middleware"} =
             request.pipeline_result
  end

  test "no On error anywhere: the failure stands (the codec fails closed)" do
    {request, [applied]} = cascade([pipeline("route", %{on_receive: [fail("failed")]})])

    assert %{status: :error, error: %Error{type: "failed", pipeline_id: "route"}, handled_by: nil} =
             request.pipeline_result

    assert applied.result.status == :error
  end

  describe "the content type a failure fails closed with" do
    test "the request's Accept, else its own content type, else JSON" do
      p = pipeline("route", %{on_receive: [fail("failed")]})

      for {headers, type} <- [
            {%{"Accept" => "application/xml"}, "application/xml"},
            {%{"accept" => "*/*", "content-type" => "text/xml"}, "text/xml"},
            {%{"accept" => "application/json", "content-type" => "text/xml"}, "application/json"},
            {%{}, "application/json"}
          ] do
        {request, _applied} = cascade([p], %{@request | headers: headers})
        assert %{status: :error, fail_closed_type: ^type} = request.pipeline_result
      end
    end

    test "a response-phase failure: the response's type when Accept names none" do
      p = pipeline("route", %{on_send: [fail("failed")]})
      response = %{status: 200, headers: %{"content-type" => "application/xml"}}

      result = Runner.run_response([p], response, Runner.exchange(@request))
      assert %{status: :error, fail_closed_type: "application/xml"} = Runner.stop(result.exchange)

      request = %{@request | headers: %{"accept" => "application/json"}}
      result = Runner.run_response([p], response, Runner.exchange(request))
      assert %{fail_closed_type: "application/json"} = Runner.stop(result.exchange)
    end

    test "a body phase: the body's content type as the earlier steps left it" do
      # A step that reads the body runs in the body phase; this one fails.
      script = %{
        "plugin" => "script",
        "settings" => %{
          "direction" => "response",
          "language" => "lua",
          "source" => "if res.body then error('boom') end"
        }
      }

      p = pipeline("route", %{on_send: [script]})

      exchange =
        Runner.exchange(@request)
        |> Map.put(:response, %{status: 200, headers: %{"content-type" => "application/json"}})

      capture_log(fn ->
        send(
          self(),
          {:result, Runner.run_body([p], :response_body, "<a/>", "text/xml", exchange)}
        )
      end)

      assert_received {:result, result}
      assert %{status: :error, fail_closed_type: "text/xml"} = Runner.stop(result.exchange)
    end

    test "an answered failure names none" do
      p = pipeline("route", %{on_receive: [fail("failed")], on_error: [respond(500)]})

      {request, _applied} =
        cascade([p], %{@request | headers: %{"accept" => "application/xml"}})

      refute Map.has_key?(request.pipeline_result, :fail_closed_type)
    end
  end

  test "an On error that does not answer leaves the error" do
    p = pipeline("route", %{on_receive: [fail("failed")], on_error: [set("X-Seen", "1")]})
    {request, _applied} = cascade([p])
    # FR-018: `handled_by` names a handler that answered; the ones tried are
    # in `handlers`.
    assert %{status: :error, handled_by: nil, handlers: ["route"]} = request.pipeline_result
  end

  # FR-018: an On error that fails passes its own error on, with the
  # original as its cause.
  test "a failure inside On error fails closed with its own error, the original its cause" do
    log =
      capture_log(fn ->
        Logger.put_module_level(Runner, :error)
        on_exit(fn -> Logger.delete_module_level(Runner) end)

        # The line goes at the pipeline's level (default debug).
        p =
          pipeline(
            "route",
            %{on_receive: [fail("original")], on_error: [fail("again"), respond(200)]},
            %{failure_log_level: "error"}
          )

        {request, _applied} = cascade([p])

        assert %{status: :error, error: %Error{type: "again", cause: %Error{type: "original"}}} =
                 request.pipeline_result
      end)

    assert log =~ "On error failed"
  end

  test "a Respond step answers the cascade too, and stops it" do
    first = pipeline("first", %{on_receive: [respond(200, "pong")]}, %{continue: true})
    later = pipeline("later", %{on_receive: [set("X-Later", "1")]})

    {request, applied} = cascade([first, later])
    assert [%{id: "first"}] = applied

    assert %{status: :respond, answer: %{status: 200, body: "pong"}, pipeline_id: "first"} =
             request.pipeline_result

    refute Map.has_key?(request.headers, "X-Later")
  end

  test "On error runs in the response phase for a response-phase error" do
    p =
      pipeline("route", %{
        on_send: [fail("bad_upstream", %{"status" => 502})],
        on_error: [respond("${error.status}", "replaced")]
      })

    result = Runner.run_response([p], %{status: 200, headers: %{}}, Runner.exchange(@request))

    assert result.status == :respond
    assert result.answer.status == 502
    assert %{status: :respond, handled_by: "route"} = Runner.stop(result.exchange)
    assert [outcomes] = result.outcomes

    assert Enum.any?(
             outcomes,
             &match?(%{section: :on_error, phase: :response, outcome: :responded}, &1)
           )
  end

  test "a step in On error that cannot run in the phase is skipped as not_in_phase" do
    append = %{
      "plugin" => "transform",
      "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
    }

    p = pipeline("route", %{on_receive: [fail("x")], on_error: [append, respond(418)]})

    {request, [applied]} = cascade([p])
    assert %{status: :respond, answer: %{status: 418}} = request.pipeline_result

    assert Enum.any?(
             applied.step_outcomes,
             &match?(
               %{section: :on_error, outcome: :skipped, summary: %{reason: "not_in_phase"}},
               &1
             )
           )
  end

  test "error.* is readable in On error conditions" do
    is_quota = %{"type" => "error", "name" => "type", "operator" => "equals", "value" => "quota"}

    on_error = [
      %{
        "id" => "pick",
        "type" => "choice",
        "branches" => [%{"when" => [is_quota], "steps" => [respond(429)]}],
        "otherwise" => [respond(500)]
      }
    ]

    {request, _} = cascade([pipeline("a", %{on_receive: [fail("quota")], on_error: on_error})])
    assert request.pipeline_result.answer.status == 429

    {request, _} = cascade([pipeline("b", %{on_receive: [fail("other")], on_error: on_error})])
    assert request.pipeline_result.answer.status == 500
  end

  describe "upstream_failure/5" do
    test "runs On error of the last applied pipeline that has one, with the error and its status" do
      first =
        pipeline("first", %{
          on_error: [respond("${error.status}", "${error.type} ${error.status}")]
        })

      last = pipeline("last", %{on_receive: [set("X", "1")]})

      assert {:respond, answer, %{handled_by: "first"}} =
               Runner.upstream_failure(
                 [first, last],
                 "connection",
                 "connection refused",
                 502,
                 Runner.exchange(@request)
               )

      assert answer.status == 502
      assert answer.body == "connection 502"
    end

    test "the stop names On error's answering step; an upstream failure has none of its own" do
      p = pipeline("p", %{on_error: [Map.put(respond("${error.status}"), "id", "answer-down")]})

      assert {:respond, _answer, %{summary: %{step_id: "answer-down", error: error}}} =
               Runner.upstream_failure(
                 [p],
                 "connection",
                 "DNS resolution failed",
                 502,
                 Runner.exchange(@request)
               )

      assert error.step_id == nil
    end

    test "nothing to run: the proxy's own answer stands" do
      assert {:none, %{handled_by: nil}} =
               Runner.upstream_failure(
                 [pipeline("p", %{})],
                 "timeout",
                 "head timeout",
                 504,
                 Runner.exchange(@request)
               )
    end
  end
end
