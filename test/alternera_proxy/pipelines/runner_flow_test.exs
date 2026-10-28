defmodule AlterneraProxy.Pipelines.RunnerFlowTest do
  @moduledoc """
  The sections at the runner level (spec 056 S1, `contracts/the-flow.md`
  cases 1–5, 8, 9 and 10): matched pipelines nest by priority. Each
  pipeline's Before runs outer to inner, its After inner to outer, and a
  pipeline whose Implementation is its own steps makes the response
  itself, gets its own After on it, and ends the matched set. Most
  pipelines here are written as one list with the pivot in it, which
  `Runner.prepare/2` cuts into the sections (`Flow.from_list/1`).

  Pipelines A (priority 10), B (40) and C (100). Their steps append their
  letter to the variable `order` on the request side and to `back` on the
  response side, so the variables read the order the sides ran in.

  async: false — the Request step's forward side is stubbed through the
  application env (case 10).
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Error

  defmodule StubCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    @impl true
    def request(_call, _opts) do
      {status, headers, body} = Agent.get(__MODULE__, & &1)
      {:ok, %{status: status, headers: headers, body: body, exchange_id: "call-1"}}
    end
  end

  @request %{
    id: "exch-1",
    method: "GET",
    host: "api.test",
    url: "http://api.test/orders",
    path: "/orders",
    headers: %{"accept" => "application/json"}
  }

  @response %{status: 200, headers: %{"content-type" => "application/json"}, body: <<>>}

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)

    start_supervised!(%{
      id: StubCall,
      start:
        {Agent, :start_link,
         [fn -> {200, [{"content-type", "application/json"}], "{}"} end, [name: StubCall]]}
    })

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    :ok
  end

  # ── building blocks ────────────────────────────────────────────────────

  defp pipeline(id, priority, sections) do
    %{id: id, name: id, tenant_id: "t", priority: priority}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: "t", pipeline_id: id, pipeline_name: id}))
  end

  # Appends `letter` to the header `name` of the message the step works on:
  # a header every pipeline sees, where a variable is each pipeline's own
  # (spec 063 S3).
  defp mark(id, side, name, letter),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return (#{side}.headers["#{name}"] or "") .. "#{letter}"|,
        "targets" => [%{"output" => "body", "to" => %{"in" => "#{place(side)}", "name" => name}}]
      }
    }

  defp place("req"), do: "request_headers"
  defp place("res"), do: "response_headers"

  defp above(letter), do: mark("above-#{letter}", "req", "x-order", letter)
  defp below(letter), do: mark("below-#{letter}", "res", "x-back", String.downcase(letter))

  # The order the response sides ran in, off the response (or the answer
  # that replaced it).
  defp back(%{answer: %{headers: headers}}) when not is_nil(headers),
    do: header(headers, "x-back")

  defp back(%{message: %{headers: headers}}), do: header(headers, "x-back")

  defp header(headers, name),
    do:
      Enum.find_value(headers, fn {key, value} ->
        if String.downcase(to_string(key)) == name, do: value
      end)

  defp continue(id \\ "next"), do: %{"id" => id, "plugin" => "continue"}
  defp upstream(id \\ "upstream"), do: %{"id" => id, "plugin" => "upstream"}

  defp respond(id, status, body),
    do: %{
      "id" => id,
      "plugin" => "respond",
      "settings" => %{"status" => status, "body" => body, "content_type" => "text/plain"}
    }

  defp fail(id, type, status),
    do: %{
      "id" => id,
      "plugin" => "fail",
      "settings" => %{"type" => type, "message" => "boom", "status" => status}
    }

  defp set_header(id, name, value),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  # A Script whose returned value is its default output: a producing step.
  defp produce(id, body),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => ~s|return "#{body}"|}
    }

  defp request_step(id, extra \\ %{}),
    do: %{
      "id" => id,
      "plugin" => "request",
      "settings" =>
        Map.merge(
          %{
            "method" => "GET",
            "url" => "https://backend.example/languages",
            "proxy_user_id" => "0192f0c4-0000-7000-8000-000000000001"
          },
          extra
        )
    }

  defp onion(letter), do: %{flow: [above(letter), continue(), below(letter)]}

  # The cascade as the evaluator runs it: request sides outer to inner,
  # until a pipeline does not continue.
  defp cascade(pipelines, request \\ @request) do
    {request, applied} =
      Enum.reduce_while(pipelines, {request, []}, fn pipeline, {request, applied} ->
        {next, one, continue?} = Runner.cascade_step(pipeline, request)
        acc = {next, applied ++ [one]}
        if continue?, do: {:cont, acc}, else: {:halt, acc}
      end)

    Runner.finish_cascade(request, applied)
  end

  defp quiet(fun) do
    capture_log(fn -> send(self(), {:quiet, fun.()}) end)
    assert_received {:quiet, value}
    value
  end

  # ── case 1 ─────────────────────────────────────────────────────────────

  describe "case 1: three onions" do
    test "request sides A,B,C; response sides C,B,A; outcomes stay in cascade order" do
      a = pipeline("A", 10, onion("A"))
      b = pipeline("B", 40, onion("B"))
      c = pipeline("C", 100, onion("C"))

      {request, applied} = cascade([a, b, c])

      assert Enum.map(applied, & &1.id) == ["A", "B", "C"]
      refute Map.has_key?(request, :pipeline_result)
      assert request.headers["x-order"] == "ABC"

      result = Runner.run_response(applied, @response, Runner.exchange(request))

      assert result.status == :cont
      assert back(result) == "cba"

      # One list of outcomes per pipeline, in the order the pipelines were
      # given, whatever order their response sides ran in; each starts with
      # its pivot's, which carries the status that came back.
      assert [
               [%{id: "next", plugin: "continue", summary: %{status: 200}}, %{id: "below-A"}],
               [%{id: "next"}, %{id: "below-B"}],
               [%{id: "next"}, %{id: "below-C"}]
             ] = result.outcomes
    end

    test "the response body phase walks inner to outer too" do
      body_step = fn letter ->
        %{
          "id" => "body-#{letter}",
          "plugin" => "script",
          "settings" => %{"language" => "lua", "source" => ~s|return res.body .. "#{letter}"|}
        }
      end

      a = pipeline("A", 10, %{flow: [continue(), body_step.("a")]})
      c = pipeline("C", 100, %{flow: [continue(), body_step.("c")]})

      {request, applied} = cascade([a, c])
      exchange = request |> Runner.exchange() |> Map.put(:response, @response)

      result = Runner.run_body(applied, :response_body, "x", "text/plain", exchange)

      assert result.body == "xca"
      assert [[%{id: "body-a"}], [%{id: "body-c"}]] = result.outcomes
    end

    test "a pipeline whose flow reaches its Continue lets the cascade go on" do
      a = pipeline("A", 10, onion("A"))
      assert {_request, _applied, true} = Runner.cascade_step(a, @request)
    end

    test "a pipeline with Upstream, or with no pivot, ends the set" do
      up = pipeline("U", 10, %{flow: [upstream()]})
      assert {_request, _applied, false} = Runner.cascade_step(up, @request)

      none = pipeline("N", 10, %{flow: [set_header("h", "x-a", "1")]})
      assert {_request, _applied, false} = Runner.cascade_step(none, @request)
    end
  end

  # ── case 2 ─────────────────────────────────────────────────────────────

  describe "case 2: an inner pipeline's own implementation makes the response" do
    test "its result answers; its own After and the outer ones run on it, inner first" do
      a = pipeline("A", 10, onion("A"))
      b = pipeline("B", 40, onion("B"))

      c =
        pipeline("C", 100, %{
          before: [above("C")],
          implementation: [produce("make", "from C")],
          after: [below("C")]
        })

      {request, applied} = cascade([a, b, c])

      assert %{
               status: :respond,
               answer: %{status: 200, body: "from C"},
               pipeline_id: "C",
               step_id: "make"
             } = request.pipeline_result

      assert request.headers["x-order"] == "ABC"

      answer = request.pipeline_result.answer
      response = %{status: answer.status, headers: Map.new(answer.headers), body: answer.body}
      result = Runner.run_response(applied, response, Runner.exchange(request))

      assert result.status == :cont
      assert back(result) == "cba"

      assert [
               [%{id: "next"}, %{id: "below-A"}],
               [%{id: "next"}, %{id: "below-B"}],
               [%{id: "below-C"}]
             ] =
               result.outcomes
    end

    test "a Respond among the implementation's own steps also gets its After" do
      c =
        pipeline("C", 100, %{
          implementation: [respond("made", 201, "made")],
          after: [below("C")]
        })

      {request, applied} = cascade([c])

      assert %{status: :respond, answer: %{status: 201}, step_id: "made"} =
               request.pipeline_result

      answer = request.pipeline_result.answer
      response = %{status: answer.status, headers: Map.new(answer.headers), body: answer.body}
      result = Runner.run_response(applied, response, Runner.exchange(request))

      assert back(result) == "c"
    end

    test "a response target written on the request side of a pivotless flow is the response" do
      write_status = %{
        "id" => "status",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => "return 201",
          "targets" => [%{"output" => "body", "to" => %{"in" => "response_status"}}]
        }
      }

      c = pipeline("C", 100, %{flow: [write_status, produce("make", "made")]})
      {request, _applied} = cascade([c])

      assert %{status: :respond, answer: %{status: 201, body: "made"}} = request.pipeline_result
    end
  end

  # ── case 3 ─────────────────────────────────────────────────────────────

  describe "case 3: a Respond in Before" do
    test "its implementation and its own After do not run; the outer Afters do" do
      a = pipeline("A", 10, onion("A"))
      b = pipeline("B", 40, onion("B"))

      c =
        pipeline("C", 100, %{
          before: [respond("stop", 418, "short")],
          implementation: [continue()],
          after: [below("C")]
        })

      {request, applied} = cascade([a, b, c])

      assert %{status: :respond, answer: %{status: 418}, pipeline_id: "C", step_id: "stop"} =
               request.pipeline_result

      answer = request.pipeline_result.answer
      response = %{status: answer.status, headers: Map.new(answer.headers), body: answer.body}
      result = Runner.run_response(applied, response, Runner.exchange(request))

      assert back(result) == "ba"
      assert [[_pivot_a, _below_a], [_pivot_b, _below_b], []] = result.outcomes
    end
  end

  # ── case 4 ─────────────────────────────────────────────────────────────

  describe "case 4: a failure surfaces at the outer pivot" do
    test "a Try around A's Continue catches B's failure; A's steps below the Try run on the answer" do
      a =
        pipeline("A", 10, %{
          flow: [
            above("A"),
            %{
              "type" => "try",
              "id" => "wrap",
              "steps" => [continue()],
              "catches" => [
                %{"errors" => ["*"], "steps" => [respond("shape", 503, "caught ${error.type}")]}
              ]
            },
            set_header("stamp", "x-a", "1"),
            below("A")
          ]
        })

      b = pipeline("B", 40, %{flow: [above("B"), continue(), fail("bad", "teapot", 418)]})
      c = pipeline("C", 100, onion("C"))

      {request, applied} = cascade([a, b, c])

      result =
        quiet(fn -> Runner.run_response(applied, @response, Runner.exchange(request)) end)

      assert result.status == :respond
      assert %{status: 503, body: "caught teapot"} = result.answer
      assert {"x-a", "1"} in Enum.to_list(result.answer.headers)
      # C below ran first, B failed, A's catch answered, A below ran on it
      # (the catch's answer replaced the response C's step had written).
      assert [%{id: "below-C", outcome: :applied}] =
               result.outcomes |> List.last() |> Enum.filter(&(&1.id == "below-C"))

      assert back(result) == "a"
      # The answer is A's catch's; the error it caught is B's.
      assert %{
               status: :respond,
               pipeline_id: "A",
               step_id: "shape",
               error: %Error{pipeline_id: "B"}
             } =
               Runner.stop(result.exchange)
    end

    test "an upstream failure goes to the catch of the innermost pivot in a Try first" do
      a =
        pipeline("A", 10, %{
          flow: [
            %{
              "type" => "try",
              "id" => "wrap",
              "steps" => [continue()],
              "catches" => [
                %{"errors" => ["connection"], "steps" => [respond("shape", 504, "${error.type}")]}
              ]
            },
            below("A")
          ],
          on_error: [respond("last", 500, "on error")]
        })

      {request, applied} = cascade([a])

      assert {:respond, %{status: 504, body: "connection"}, _handled} =
               quiet(fn ->
                 Runner.upstream_failure(
                   applied,
                   "connection",
                   "refused",
                   502,
                   Runner.exchange(request)
                 )
               end)
    end
  end

  # ── case 5 ─────────────────────────────────────────────────────────────

  describe "case 5: On error, innermost first, outward" do
    test "B's On error does not answer; A's does; A's own steps below do not run" do
      a =
        pipeline("A", 10, %{
          flow: [above("A"), continue(), below("A")],
          on_error: [respond("a-handles", 500, "A: ${error.type}")]
        })

      b =
        pipeline("B", 40, %{
          flow: [above("B"), continue(), fail("bad", "teapot", 418)],
          on_error: [set_header("b-tries", "x-b", "1")]
        })

      c = pipeline("C", 100, onion("C"))

      {request, applied} = cascade([a, b, c])

      result =
        quiet(fn -> Runner.run_response(applied, @response, Runner.exchange(request)) end)

      assert result.status == :respond
      assert %{status: 500, body: "A: teapot"} = result.answer
      # C below ran; A's On error answer replaced the response it wrote.
      assert [%{id: "below-C", outcome: :applied}] =
               result.outcomes |> List.last() |> Enum.filter(&(&1.id == "below-C"))

      assert %{status: :respond, handled_by: "A", handlers: ["B", "A"]} =
               Runner.stop(result.exchange)
    end
  end

  # ── case 8 ─────────────────────────────────────────────────────────────

  describe "case 8: Upstream in the middle" do
    test "D is not applied; the request is as C left it" do
      a = pipeline("A", 10, onion("A"))
      c = pipeline("C", 100, %{flow: [above("C"), upstream(), below("C")]})
      d = pipeline("D", 200, onion("D"))

      {request, applied} = cascade([a, c, d])

      assert Enum.map(applied, & &1.id) == ["A", "C"]
      assert request.headers["x-order"] == "AC"

      result = Runner.run_response(applied, @response, Runner.exchange(request))
      assert back(result) == "ca"
    end
  end

  # ── case 9 ─────────────────────────────────────────────────────────────

  describe "case 9: a pivotless flow that produced nothing" do
    test "fails no_response, which On error handles" do
      c =
        pipeline("C", 100, %{
          flow: [set_header("h", "x-c", "1")],
          on_error: [respond("handles", 404, "${error.type}")]
        })

      {request, _applied} = quiet(fn -> cascade([c]) end)

      assert %{
               status: :respond,
               answer: %{status: 404, body: "no_response"},
               error: %Error{type: "no_response"},
               handled_by: "C"
             } = request.pipeline_result
    end

    test "without On error it fails closed" do
      c = pipeline("C", 100, %{flow: [set_header("h", "x-c", "1")]})
      {request, _applied} = quiet(fn -> cascade([c]) end)

      assert %{status: :error, error: %Error{type: "no_response"}, handled_by: nil} =
               request.pipeline_result
    end

    test "an empty flow fails no_response too" do
      c = pipeline("C", 100, %{flow: []})
      {request, _applied} = quiet(fn -> cascade([c]) end)
      assert %{status: :error, error: %Error{type: "no_response"}} = request.pipeline_result
    end
  end

  # ── case 10 ────────────────────────────────────────────────────────────

  # The rows that make a Request's call the response: its body, its status
  # and its Content-Type, no other header of the backend's.
  @answer_rows [
    %{"output" => "body", "to" => %{"in" => "response_body"}},
    %{"output" => "status", "to" => %{"in" => "response_status"}},
    %{
      "output" => "headers",
      "key" => "content-type",
      "to" => %{"in" => "response_headers", "name" => "Content-Type"}
    }
  ]

  describe "case 10: a Request whose To rows make the response" do
    test "with no To rows it only keeps its outputs: the flow makes no response" do
      c = pipeline("C", 100, %{flow: [request_step("google", %{"targets" => []})]})
      {request, _applied} = quiet(fn -> cascade([c]) end)

      assert %{status: :error, error: %{type: "no_response"}} = request.pipeline_result
    end

    test "its status, body and Content-Type are the response, no other backend header" do
      Agent.update(StubCall, fn _ ->
        {200, [{"content-type", "application/json"}, {"server", "gws"}, {"alt-svc", "h3"}],
         ~s({"ok":true})}
      end)

      c = pipeline("C", 100, %{flow: [request_step("google", %{"targets" => @answer_rows})]})
      {request, _applied} = cascade([c])

      assert %{status: :respond, answer: answer, pipeline_id: "C", step_id: "google"} =
               request.pipeline_result

      assert answer.status == 200
      assert answer.body == ~s({"ok":true})
      assert answer.content_type == "application/json"
      names = Enum.map(answer.headers, fn {name, _} -> String.downcase(name) end)
      refute "server" in names
      refute "alt-svc" in names
    end

    test "a 500 is an http_status error that goes to On error and outward" do
      Agent.update(StubCall, fn _ -> {500, [{"content-type", "text/plain"}], "down"} end)

      a =
        pipeline("A", 10, %{
          flow: [continue()],
          on_error: [respond("a-handles", 502, "${error.type}")]
        })

      c = pipeline("C", 100, %{flow: [request_step("google")]})

      {request, _applied} = quiet(fn -> cascade([a, c]) end)

      assert %{status: :respond, answer: %{status: 502, body: "http_status"}, handled_by: "A"} =
               request.pipeline_result
    end

    test "with success_statuses 100-599 the 500 is the response" do
      Agent.update(StubCall, fn _ -> {500, [{"content-type", "text/plain"}], "down"} end)

      c =
        pipeline("C", 100, %{
          flow: [
            request_step("google", %{
              "success_statuses" => ["100-599"],
              "targets" => @answer_rows
            })
          ]
        })

      {request, _applied} = cascade([c])
      assert %{status: :respond, answer: %{status: 500, body: "down"}} = request.pipeline_result
    end
  end

  # ── the body plan ──────────────────────────────────────────────────────

  describe "plan_body/4" do
    test "holds the request body when the innermost applied pipeline has no pivot" do
      reads_body = %{
        "id" => "reads",
        "plugin" => "script",
        "settings" => %{"language" => "lua", "source" => "return req.body"}
      }

      c = pipeline("C", 100, %{flow: [reads_body]})
      {request, applied} = cascade(Enum.map([c], & &1), Map.put(@request, :method, "POST"))

      assert {:hold, _reason} = Runner.plan_body(applied, :request_body, Runner.exchange(request))
    end
  end
end
