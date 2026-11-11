defmodule AlterneraProxy.Pipelines.Constructs.CallTest do
  @moduledoc """
  A `call` step runs another pipeline of the tenant: its Before, its own
  Implementation steps and its After (a pivot is skipped), in the direction
  of the calling step's side, on the current message and exchange. The callee's
  match, priority, On error and deadline do not apply; its writes are
  there after the call; its failures are the calling step's; a missing or
  disabled callee is `not_found`; calls nest at most
  `Runner.max_call_depth/0` deep; the callee's outcomes nest under the
  calling step.

  The callee comes from the engine's cache (`Pipelines.CallTargets`): each
  test has a tenant of its own.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Constructs.Call
  alias AlterneraProxy.Pipelines.Runner

  @request %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}}

  setup do
    tenant = "tenant-#{System.unique_integer([:positive])}"
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)
    %{tenant: tenant}
  end

  defp cache(tenant, pipelines),
    do: :ets.insert(:pipelines_cache, {{tenant, :pipelines}, pipelines})

  defp stored(tenant, id, sections) do
    Map.merge(
      %{
        id: id,
        name: id,
        tenant_id: tenant,
        before: [],
        implementation: [],
        after: [],
        on_error: []
      },
      sections
    )
  end

  defp caller(tenant, sections, extra \\ %{}) do
    %{id: "caller", name: "caller", tenant_id: tenant}
    |> Map.merge(extra)
    |> Map.merge(Runner.prepare(sections, %{tenant_id: tenant, pipeline_id: "caller"}))
  end

  defp call(id),
    do: %{"plugin" => "call", "id" => "call-#{id}", "settings" => %{"pipeline_id" => id}}

  defp set(name, value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }

  defp fail(type), do: %{"plugin" => "fail", "settings" => %{"type" => type, "message" => "boom"}}

  describe "init/1" do
    test "names the pipeline it runs" do
      assert {:ok, %{pipeline_id: "p"}} = Call.init(%{"pipeline_id" => "p"})
      assert {:ok, _} = Call.init(%{"pipeline_id" => "p", "pipeline_name" => "P"})
      assert {:error, [_]} = Call.init(%{})
      assert {:error, [_]} = Call.init(%{"pipeline_id" => "p", "x" => 1})
    end

    test "names the plugin and the row in a refused input or To row" do
      assert {:error, ["Call: input 2: an input needs a name" <> _]} =
               Call.init(%{
                 "pipeline_id" => "p",
                 "inputs" => [%{"name" => "a", "value" => "x"}, %{"value" => "y"}]
               })

      assert {:error, ["Call: To row 1 (size): no output" <> _]} =
               Call.init(%{
                 "pipeline_id" => "p",
                 "targets" => [%{"output" => "size", "to" => %{"in" => "vars", "name" => "n"}}]
               })
    end

    test "takes a JSON boolean or number value as its text, and refuses an object" do
      assert {:ok, %{inputs: [%{name: "a", value: "false"}, %{name: "b", value: "3"}]}} =
               Call.init(%{
                 "pipeline_id" => "p",
                 "inputs" => [%{"name" => "a", "value" => false}, %{"name" => "b", "value" => 3}]
               })

      assert {:error, ["Call: input 1: the value of a must be text (a template): " <> hint]} =
               Call.init(%{"pipeline_id" => "p", "inputs" => [%{"name" => "a", "value" => %{}}]})

      assert hint =~ "write a boolean as true or false"
    end

    test "trims the id, and a blank one names nothing" do
      assert {:ok, %{pipeline_id: "p"}} = Call.init(%{"pipeline_id" => " p "})
      assert {:error, [_]} = Call.init(%{"pipeline_id" => "  "})
      assert {:error, [_]} = Call.init(%{"pipeline_id" => ""})
    end

    test "names its callee for the delete guard and can be stopped" do
      assert Call.calls(%{pipeline_id: "p"}) == ["p"]
    end
  end

  test "runs the callee's steps; its writes are there for the steps after", %{tenant: t} do
    cache(t, [stored(t, "tax", %{implementation: [set("X-Tax", "1")]})])
    p = caller(t, %{on_receive: [call("tax"), set("X-After", "yes")]})

    result = Runner.run_request(p, @request)
    assert result.status == :cont
    assert result.message.headers["X-Tax"] == "1"
    assert result.message.headers["X-After"] == "yes"
  end

  test "the callee's outcomes nest under the calling step", %{tenant: t} do
    cache(t, [stored(t, "tax", %{implementation: [set("X-Tax", "1")]})])
    result = Runner.run_request(caller(t, %{on_receive: [call("tax")]}), @request)

    assert [
             %{
               id: "call-tax",
               outcome: :called,
               summary: %{pipeline_id: "tax"},
               calls: [%{outcome: :applied, plugin: "rewrite"}]
             }
           ] = result.outcomes
  end

  test "from the response phase the callee's Before and After run, its pivot skipped", %{
    tenant: t
  } do
    # A call skips the callee's pivot, so the callee has no request and
    # response sides of its own: Before and After both run in the direction
    # of the calling step's side.
    cache(t, [
      stored(t, "tax", %{
        before: [set("X-Req", "1")],
        implementation: [%{"id" => "continue", "plugin" => "continue"}],
        after: [set("X-Res", "1")]
      })
    ])

    p = caller(t, %{on_send: [call("tax")]})
    result = Runner.run_response([p], %{status: 200, headers: %{}})
    assert result.message.headers["X-Res"] == "1"
    assert result.message.headers["X-Req"] == "1"
  end

  test "a call by name", %{tenant: t} do
    cache(t, [stored(t, "id-1", %{name: "tax", implementation: [set("X-Tax", "1")]})])
    p = caller(t, %{on_receive: [call("tax")]})
    assert Runner.run_request(p, @request).message.headers["X-Tax"] == "1"
  end

  test "the callee's failure is the calling step's; its own On error does not apply",
       %{tenant: t} do
    answer = %{"plugin" => "respond", "settings" => %{"status" => 418, "body" => "callee"}}

    cache(t, [stored(t, "tax", %{implementation: [fail("tax_down")], on_error: [answer]})])

    capture_log(fn ->
      result = Runner.run_request(caller(t, %{on_receive: [call("tax")]}), @request)
      assert result.status == :error
      assert result.error.type == "tax_down"
      assert result.error.step_id == "call-tax"
      assert result.error.pipeline_id == "caller"
    end)
  end

  test "the caller's error policy and On error handle it", %{tenant: t} do
    cache(t, [stored(t, "tax", %{implementation: [fail("tax_down")]})])

    capture_log(fn ->
      cont = call("tax") |> Map.put("on_error", "continue")
      result = Runner.run_request(caller(t, %{on_receive: [cont, set("X-After", "1")]}), @request)
      assert result.status == :cont
      assert result.message.headers["X-After"] == "1"

      answer = %{
        "plugin" => "respond",
        "settings" => %{"status" => 503, "body" => "${error.type}"}
      }

      p = caller(t, %{on_receive: [call("tax")], on_error: [answer]})

      {_request, _applied, false} = Runner.cascade_step(p, @request)
      result = Runner.run_request(p, @request)
      assert result.status == :error

      {request, _applied} = Runner.finish_cascade(@request, [Runner.applied(p, result)])
      assert %{pipeline_result: stop} = request
      assert %{status: :respond, answer: %{status: 503, body: "tax_down"}} = stop
    end)
  end

  test "a missing or disabled callee is not_found", %{tenant: t} do
    cache(t, [])

    capture_log(fn ->
      result = Runner.run_request(caller(t, %{on_receive: [call("gone")]}), @request)
      assert result.error.type == "not_found"
    end)
  end

  test "calls nest at most max_call_depth deep; cycles are allowed", %{tenant: t} do
    # "loop" calls itself.
    cache(t, [stored(t, "loop", %{implementation: [call("loop")]})])

    capture_log(fn ->
      result = Runner.run_request(caller(t, %{on_receive: [call("loop")]}), @request)
      assert result.error.type == "depth_exceeded"
    end)

    assert Runner.max_call_depth() == 8
  end

  test "mutual recursion ends in depth_exceeded", %{tenant: t} do
    cache(t, [
      stored(t, "ping", %{implementation: [call("pong")]}),
      stored(t, "pong", %{implementation: [call("ping")]})
    ])

    capture_log(fn ->
      result = Runner.run_request(caller(t, %{on_receive: [call("ping")]}), @request)
      assert result.status == :error
      assert result.error.type == "depth_exceeded"
    end)
  end

  test "a catch that calls back into the cycle is bounded by the depth too", %{tenant: t} do
    # Each level's body and its catch both call the next level: a catch does
    # not catch its own failure, so every path ends at max_call_depth.
    retry = %{
      "type" => "try",
      "steps" => [call("retry")],
      "catches" => [%{"steps" => [call("retry")], "then" => "continue"}]
    }

    cache(t, [stored(t, "retry", %{implementation: [retry]})])

    capture_log(fn ->
      result = Runner.run_request(caller(t, %{on_receive: [call("retry")]}), @request)
      assert result.status == :error
      assert result.error.type == "depth_exceeded"
    end)
  end

  test "an On error that calls its own pipeline ends", %{tenant: t} do
    cache(t, [stored(t, "caller", %{implementation: [fail("broken")]})])
    p = caller(t, %{on_receive: [fail("broken")], on_error: [call("caller")]})

    capture_log(fn ->
      result = Runner.run_request(p, @request)
      assert result.status == :error

      {request, _applied} = Runner.finish_cascade(@request, [Runner.applied(p, result)])
      assert %{pipeline_result: %{status: :error}} = request
    end)
  end

  test "the callee's deadline does not apply: the caller's budget does", %{tenant: t} do
    cache(t, [stored(t, "tax", %{deadline_ms: 1, implementation: [set("X-Tax", "1")]})])
    p = caller(t, %{on_receive: [call("tax")]})
    assert Runner.run_request(p, @request).message.headers["X-Tax"] == "1"
  end
end
