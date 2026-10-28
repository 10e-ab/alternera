defmodule AlterneraProxy.Pipelines.RunnerOnErrorPropagationTest do
  @moduledoc """
  On error propagation (spec 056 S1, `contracts/the-flow.md` cases 5, 6
  and 7; research R7): an error nobody caught goes to the On error of the
  failing pipeline, then outward. An On error that finishes without
  answering passes the same error on; one that fails passes its own error
  with the original as `cause`. The exchange fails closed only when none
  answers. `handle_error/5` reports every handler tried (`handlers`) and
  the one that answered (`handled_by`, nil when none did). The variables a
  handler writes, inner parameters among them, reach the next one.
  """
  # async: false — one test asserts on a log line, which needs the Runner's
  # module log level lowered, and that level is global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Runner.Error

  @request %{
    id: "exch-1",
    method: "GET",
    host: "api.test",
    url: "http://api.test/orders",
    path: "/orders",
    headers: %{}
  }

  @response %{status: 200, headers: %{}, body: <<>>}

  defp pipeline(id, priority, sections) do
    %{id: id, name: id, tenant_id: "t", priority: priority}
    |> Map.merge(Runner.prepare(sections, %{tenant_id: "t", pipeline_id: id, pipeline_name: id}))
  end

  defp continue, do: %{"id" => "next", "plugin" => "continue"}

  defp respond(id, status, body),
    do: %{
      "id" => id,
      "plugin" => "respond",
      "settings" => %{"status" => status, "body" => body, "content_type" => "text/plain"}
    }

  defp fail(id, type, status \\ 500),
    do: %{
      "id" => id,
      "plugin" => "fail",
      "settings" => %{"type" => type, "message" => "boom #{type}", "status" => status}
    }

  defp set_header(id),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-#{id}" => "1"}}]}
    }

  # A Script that writes `value` to `to` and does not answer.
  defp write(id, to, value),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => "return #{inspect(value)}", "target" => to}
    }

  defp cascade(pipelines) do
    {request, applied} =
      Enum.reduce_while(pipelines, {@request, []}, fn pipeline, {request, applied} ->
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

  describe "the request phase" do
    test "case 5: the inner On error does not answer, the outer one does" do
      a =
        pipeline("A", 10, %{flow: [continue()], on_error: [respond("a", 503, "A ${error.type}")]})

      b = pipeline("B", 40, %{flow: [continue()], on_error: [set_header("b")]})
      c = pipeline("C", 100, %{flow: [fail("bad", "teapot")]})

      {request, applied} = quiet(fn -> cascade([a, b, c]) end)

      assert %{
               status: :respond,
               answer: %{status: 503, body: "A teapot"},
               handled_by: "A",
               handlers: ["B", "A"],
               error: %Error{type: "teapot"}
             } = request.pipeline_result

      # Each handler's outcomes go to its own pipeline.
      outcome_ids = fn id ->
        applied |> Enum.find(&(&1.id == id)) |> Map.fetch!(:step_outcomes) |> Enum.map(& &1[:id])
      end

      assert "b" in outcome_ids.("B")
      assert "a" in outcome_ids.("A")
    end

    test "case 5: a pipeline without On error is passed over" do
      a = pipeline("A", 10, %{flow: [continue()], on_error: [respond("a", 503, "A")]})
      b = pipeline("B", 40, %{flow: [continue()]})
      c = pipeline("C", 100, %{flow: [fail("bad", "teapot")]})

      {request, _applied} = quiet(fn -> cascade([a, b, c]) end)
      assert %{handled_by: "A", handlers: ["A"]} = request.pipeline_result
    end

    test "case 6: none answers, so the exchange fails closed; every handler tried is listed" do
      a = pipeline("A", 10, %{flow: [continue()], on_error: [set_header("a")]})
      b = pipeline("B", 40, %{flow: [continue()], on_error: [set_header("b")]})
      c = pipeline("C", 100, %{flow: [fail("bad", "teapot")], on_error: [set_header("c")]})

      {request, _applied} = quiet(fn -> cascade([a, b, c]) end)

      assert %{
               status: :error,
               error: %Error{type: "teapot"},
               handlers: ["C", "B", "A"],
               handled_by: nil
             } = request.pipeline_result
    end

    test "case 7: an On error that fails passes its own error, the original as cause" do
      a =
        pipeline("A", 10, %{
          flow: [continue()],
          on_error: [respond("a", 500, "${error.type}/${error.cause.type}")]
        })

      c =
        pipeline("C", 100, %{
          flow: [fail("bad", "teapot")],
          on_error: [fail("own", "handler_broke")]
        })

      {request, _applied} = quiet(fn -> cascade([a, c]) end)

      assert %{
               status: :respond,
               answer: %{body: "handler_broke/teapot"},
               handled_by: "A",
               handlers: ["C", "A"],
               error: %Error{type: "handler_broke", cause: %Error{type: "teapot"}}
             } = request.pipeline_result
    end

    test "the outer On error reads its own variables, not those an inner one wrote (spec 063 V6)" do
      a =
        pipeline("A", 10, %{
          flow: [continue()],
          on_error: [respond("a", 404, "A ${var.status_from_b}")]
        })

      b =
        pipeline("B", 40, %{
          flow: [continue()],
          on_error: [write("b", %{"in" => "vars", "name" => "status_from_b"}, "own")]
        })

      c = pipeline("C", 100, %{flow: [fail("bad", "teapot")]})

      {request, _applied} = quiet(fn -> cascade([a, b, c]) end)

      assert %{answer: %{status: 404, body: "A "}, handlers: ["B", "A"]} =
               request.pipeline_result
    end

    test "an inner On error fills an inner parameter the outer On error reads as input" do
      a =
        %{
          "id" => "a",
          "plugin" => "respond",
          "settings" => %{"status" => 404, "body" => "A ${input.own}"}
        }
        |> then(&pipeline("A", 10, %{flow: [continue()], on_error: [&1]}))
        |> Map.put(:parameters, [
          %{"name" => "own", "kind" => "inner", "type" => "text", "required" => false}
        ])

      b =
        pipeline("B", 40, %{
          flow: [continue()],
          on_error: [write("b", %{"in" => "outer", "name" => "own"}, "from B")]
        })

      c = pipeline("C", 100, %{flow: [fail("bad", "teapot")]})

      {request, _applied} = quiet(fn -> cascade([a, b, c]) end)

      assert %{answer: %{body: "A from B"}, handled_by: "A"} = request.pipeline_result
    end

    test "each handler that did not answer is logged" do
      a = pipeline("A", 10, %{flow: [continue()], on_error: [respond("a", 503, "A")]})
      # The line goes at the handling pipeline's level (default debug).
      c =
        "C"
        |> pipeline(100, %{flow: [fail("bad", "teapot")], on_error: [set_header("c")]})
        |> Map.put(:failure_log_level, "warning")

      Logger.put_module_level(Runner, :warning)
      on_exit(fn -> Logger.delete_module_level(Runner) end)

      log = capture_log([level: :warning], fn -> cascade([a, c]) end)
      assert log =~ ~r/On error of .*C.* did not answer/
    end
  end

  describe "the response phase" do
    test "case 5: propagation outward from the failing pipeline" do
      a =
        pipeline("A", 10, %{flow: [continue()], on_error: [respond("a", 503, "A ${error.type}")]})

      b =
        pipeline("B", 40, %{
          flow: [continue(), fail("bad", "teapot")],
          on_error: [set_header("b")]
        })

      c = pipeline("C", 100, %{flow: [continue()]})

      {request, applied} = cascade([a, b, c])

      result =
        quiet(fn -> Runner.run_response(applied, @response, Runner.exchange(request)) end)

      assert result.status == :respond
      assert %{status: 503, body: "A teapot"} = result.answer

      assert %{handled_by: "A", handlers: ["B", "A"]} = Runner.stop(result.exchange)
    end

    test "case 6: none answers" do
      a = pipeline("A", 10, %{flow: [continue()], on_error: [set_header("a")]})
      b = pipeline("B", 40, %{flow: [continue(), fail("bad", "teapot")]})

      {request, applied} = cascade([a, b])

      result =
        quiet(fn -> Runner.run_response(applied, @response, Runner.exchange(request)) end)

      assert result.status == :error

      assert %{status: :error, handlers: ["A"], handled_by: nil} = Runner.stop(result.exchange)
    end

    test "the outer On error reads its own variables, not those an inner one wrote (spec 063 V6)" do
      a =
        pipeline("A", 10, %{
          flow: [continue()],
          on_error: [respond("a", 404, "A ${var.status_from_b}")]
        })

      b =
        pipeline("B", 40, %{
          flow: [continue(), fail("bad", "teapot")],
          on_error: [write("b", %{"in" => "vars", "name" => "status_from_b"}, "own")]
        })

      {request, applied} = cascade([a, b])

      result =
        quiet(fn -> Runner.run_response(applied, @response, Runner.exchange(request)) end)

      assert %{status: 404, body: "A "} = result.answer
    end

    test "case 7: cause in the response phase" do
      a =
        pipeline("A", 10, %{
          flow: [continue()],
          on_error: [respond("a", 500, "${error.cause.type}")]
        })

      b =
        pipeline("B", 40, %{
          flow: [continue(), fail("bad", "teapot")],
          on_error: [fail("own", "handler_broke")]
        })

      {request, applied} = cascade([a, b])

      result =
        quiet(fn -> Runner.run_response(applied, @response, Runner.exchange(request)) end)

      assert %{body: "teapot"} = result.answer
    end
  end

  describe "handle_error/5" do
    test "returns the handlers tried, each one's outcomes, and the one that answered" do
      a = pipeline("A", 10, %{flow: [continue()], on_error: [respond("a", 503, "A")]})
      b = pipeline("B", 40, %{flow: [continue()], on_error: [set_header("b")]})
      error = Error.new("teapot", "boom", pipeline_id: "B")

      handled =
        quiet(fn ->
          Runner.handle_error([b, a], error, :request, @request, Runner.exchange(@request))
        end)

      assert %{
               summary: %{status: :respond, handled_by: "A"},
               handlers: ["B", "A"],
               handled_by: "A",
               outcomes_by_handler: [{"B", [%{id: "b"}]}, {"A", [%{id: "a"}]}]
             } = handled
    end

    test "with no On error anywhere: no handlers, nil handled_by" do
      a = pipeline("A", 10, %{flow: [continue()]})
      error = Error.new("teapot", "boom", pipeline_id: "A")

      assert %{handlers: [], handled_by: nil, outcomes_by_handler: [], summary: %{status: :error}} =
               Runner.handle_error([a], error, :request, @request, Runner.exchange(@request))
    end
  end

  describe "Error.summary/1" do
    test "emits the cause, nested one level" do
      inner = Error.new("teapot", "inner")
      middle = %{Error.new("handler_broke", "middle") | cause: inner}
      outer = %{Error.new("again", "outer") | cause: middle}

      summary = Error.summary(outer)
      assert %{type: "again", cause: %{type: "handler_broke"} = cause} = summary
      refute Map.has_key?(cause, :cause)
    end
  end
end
