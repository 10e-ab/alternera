defmodule AlterneraProxy.Pipelines.RunnerScopedVarsTest do
  @moduledoc """
  Each pipeline has its own variables (spec 063 S3, contract V1 to V8): a
  pipeline reads what its own steps wrote, in any later phase; another
  pipeline on the same exchange holds its own under the same names; a
  called pipeline starts with none and hands none back; the 64-variable
  cap is per pipeline. The values written to a wrapper's inner parameters
  (`{"in": "outer"}`) still reach the wrapper.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Runner

  @request %{headers: %{}, query_string: "", url: "http://h/p"}
  @response %{status: 200, headers: %{}}

  defp script(source, target),
    do: %{
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => source, "target" => target}
    }

  defp write(name, value), do: script(~s|return "#{value}"|, %{"in" => "vars", "name" => name})

  defp copy(name, header),
    do: script(~s|return vars.#{name} or "none"|, %{"in" => "response_headers", "name" => header})

  defp pipeline(id, before, after_steps \\ [], extra \\ %{}) do
    sections = Map.merge(%{on_receive: before, on_send: after_steps}, extra)
    Map.merge(%{id: id, name: id, tenant_id: nil}, Runner.prepare(sections))
  end

  defp cascade(pipelines) do
    Enum.reduce(pipelines, @request, fn pipeline, request ->
      {message, _applied, _continue?} = Runner.cascade_step(pipeline, request)
      message
    end)
  end

  defp respond(pipelines) do
    message = cascade(pipelines)
    Runner.run_response(pipelines, @response, Runner.exchange(message))
  end

  test "a pipeline's After reads what its Before wrote (V1)" do
    result = respond([pipeline("a", [write("x", "a1")], [copy("x", "x-a")])])
    assert result.message.headers["x-a"] == "a1"
  end

  test "two pipelines each keep their own x, over the request and the response (V8)" do
    outer = pipeline("outer", [write("x", "outer")], [copy("x", "x-outer")])
    inner = pipeline("inner", [write("x", "inner")], [copy("x", "x-inner")])

    result = respond([outer, inner])

    assert result.message.headers["x-outer"] == "outer"
    assert result.message.headers["x-inner"] == "inner"
  end

  test "a pipeline does not read a variable another wrote (V3, at run time)" do
    wrapper = pipeline("wrapper", [write("x", "w")])
    inner = pipeline("inner", [], [copy("x", "x-inner")])

    assert respond([wrapper, inner]).message.headers["x-inner"] == "none"
  end

  test "a scope given without an owner is kept: the first pipeline takes it over" do
    request =
      Map.put(@request, :pipeline_state, %{var_scopes: %{"a" => %{"x" => "stored"}}})

    {message, _applied, _continue?} =
      Runner.cascade_step(
        pipeline("a", [script(~s|return vars.x|, %{"in" => "vars", "name" => "seen"})]),
        request
      )

    assert message.pipeline_vars["seen"] == "stored"
  end

  test "a pipeline's request-side variables are its own on the next pipeline's request" do
    a = pipeline("a", [write("x", "a")])
    b = pipeline("b", [script(~s|return vars.x or "none"|, %{"in" => "vars", "name" => "seen"})])

    message = cascade([a, b])
    assert message.pipeline_vars["seen"] == "none"
    refute Map.has_key?(message.pipeline_vars, "x")
  end

  test "each pipeline holds up to 64 of its own (V7, V8)" do
    many = fn id ->
      pipeline(id, [
        script(
          ~s|for i = 1, 64 do vars["v" .. i] = i end return "ok"|,
          %{"in" => "vars", "name" => "v1"}
        )
      ])
    end

    sixty_four = fn id ->
      pipeline(id, Enum.map(1..64, &write("v#{&1}", id)))
    end

    message = cascade([sixty_four.("a"), sixty_four.("b")])
    assert map_size(message.pipeline_vars) == 64
    assert message.pipeline_vars["v1"] == "b"

    sixty_five = pipeline("c", Enum.map(1..65, &write("v#{&1}", "c")))

    capture_log(fn ->
      result = Runner.run_request(sixty_five, @request)
      assert result.status == :error
      assert result.error.message =~ "a pipeline holds at most 64 variables"
    end)

    _ = many
  end

  describe "calls" do
    setup do
      tenant = "tenant-#{System.unique_integer([:positive])}"
      on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)

      helper = %{
        id: "helper",
        name: "helper",
        tenant_id: tenant,
        parameters: [],
        before: [],
        implementation: [
          script(~s|return vars.t or "empty"|, %{"in" => "vars", "name" => "seen"}),
          write("t", "set-by-helper"),
          %{
            "plugin" => "return",
            "settings" => %{"value" => "${var.seen}"}
          }
        ],
        after: [],
        on_error: []
      }

      :ets.insert(:pipelines_cache, {{tenant, :pipelines}, [helper]})
      %{tenant: tenant}
    end

    defp call(target),
      do: %{
        "plugin" => "call",
        "settings" => %{
          "pipeline_id" => "helper",
          "inputs" => [],
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => target}}]
        }
      }

    test "each call starts with none, and the caller's t stays its own (V4)", %{tenant: t} do
      caller = %{
        pipeline("caller", [write("t", "mine"), call("first"), call("second")])
        | tenant_id: t
      }

      message = cascade([caller])

      assert message.pipeline_vars["first"] == "empty"
      assert message.pipeline_vars["second"] == "empty"
      assert message.pipeline_vars["t"] == "mine"
      refute Map.has_key?(message.pipeline_vars, "seen")
    end

    test "a script's vars are the same after pipeline.call (V5)", %{tenant: t} do
      source = ~S"""
      vars.t = "mine"
      local before = vars.t
      pipeline.call("helper")
      return before .. "/" .. tostring(vars.t)
      """

      caller = %{
        pipeline("caller", [script(source, %{"in" => "vars", "name" => "out"})])
        | tenant_id: t
      }

      assert cascade([caller]).pipeline_vars["out"] == "mine/mine"
    end
  end

  test "an outer pipeline's On error reads its own variables, not the failing one's (V6)" do
    fail = %{
      "plugin" => "fail",
      "settings" => %{"type" => "boom", "message" => "x", "status" => 500}
    }

    flow = fn id, sections ->
      Map.merge(%{id: id, name: id, tenant_id: nil}, Runner.prepare(sections))
    end

    outer =
      flow.("outer", %{
        before: [write("x", "outer")],
        implementation: [%{"id" => "next", "plugin" => "continue"}],
        after: [],
        on_error: [
          %{
            "plugin" => "respond",
            "settings" => %{
              "status" => 500,
              "body" => "x=${var.x}",
              "content_type" => "text/plain"
            }
          }
        ]
      })

    inner =
      flow.("inner", %{
        before: [write("x", "inner"), fail],
        implementation: [%{"id" => "up", "plugin" => "upstream"}],
        after: [],
        on_error: []
      })

    {message, applied} =
      Enum.reduce_while([outer, inner], {@request, []}, fn pipeline, {request, applied} ->
        {next, one, continue?} = Runner.cascade_step(pipeline, request)
        acc = {next, applied ++ [one]}
        if continue?, do: {:cont, acc}, else: {:halt, acc}
      end)

    capture_log(fn ->
      {message, _applied} = Runner.finish_cascade(message, applied)
      send(self(), {:result, message.pipeline_result})
    end)

    assert_received {:result, %{status: :respond, answer: %{body: "x=outer"}}}
    _ = message
  end
end
