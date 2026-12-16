defmodule Alternera.Pipelines.SharedErrorHandlingTest do
  @moduledoc """
  One shared pipeline can handle the errors of many: the error names the
  step that failed (`error.step`), and a step that reads no body and writes
  only variables (`Plugin.neutral?/1`) runs in whichever phase the walk
  reaches it in where it could not run before — a choice that waits for the
  body, a catch or On error handling a body-phase error, a called pipeline
  whose Call is first reached in the body phase. At the top level of a
  section it keeps running in its head phase.

  The callee of a Call comes from the engine's cache (`Pipelines.CallTargets`):
  each test has a tenant of its own.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error

  @request %{
    method: "POST",
    host: "h",
    url: "http://h/orders",
    path: "/orders",
    headers: %{"content-type" => "application/json"},
    id: "exch-1"
  }

  setup do
    tenant = "tenant-#{System.unique_integer([:positive])}"
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)
    %{tenant: tenant}
  end

  defp cache(tenant, pipelines),
    do: :ets.insert(:pipelines_cache, {{tenant, :pipelines}, pipelines})

  # A callee as the cache holds it: its steps as its own Implementation (a
  # Call runs those and would skip a pivot).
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

  # `continue: true` in `extra` goes into the map `Runner.prepare/2` reads,
  # which makes a Continue pivot of it; the cascade reads the pivot.
  defp pipeline(id, sections, extra \\ %{}) do
    tenant = Map.get(extra, :tenant_id, "t")
    {continue, extra} = Map.pop(extra, :continue, false)
    sections = Map.put(sections, :continue, continue)

    %{id: id, name: id, tenant_id: tenant, priority: 100}
    |> Map.merge(
      Runner.prepare(sections, %{tenant_id: tenant, pipeline_id: id, pipeline_name: id})
    )
    |> Map.merge(extra)
  end

  # A script that reads no body and writes one variable: phase-neutral.
  defp mark(var, lua_value, id \\ nil) do
    %{
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return #{lua_value}",
        "target" => %{"in" => "vars", "name" => var}
      }
    }
    |> then(&if(id, do: Map.put(&1, "id", id), else: &1))
  end

  # A script that reads the body, so it runs in the body phase.
  defp body_step(var),
    do: %{
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return tostring(#(req.body or ''))",
        "target" => %{"in" => "vars", "name" => var}
      }
    }

  defp body_failure,
    do: %{
      "plugin" => "script",
      "id" => "explode",
      "description" => "fails on the body",
      "settings" => %{"language" => "lua", "source" => "local b = req.body\nerror('boom')"}
    }

  defp fail(type, extra \\ %{}),
    do: %{
      "plugin" => "fail",
      "id" => "refuse",
      "description" => "says no",
      "settings" => Map.merge(%{"type" => type, "message" => "no"}, extra)
    }

  defp respond(status, body),
    do: %{
      "plugin" => "respond",
      "settings" => %{"status" => status, "body" => body, "content_type" => "text/plain"}
    }

  defp respond_from(var),
    do: %{
      "plugin" => "respond",
      "settings" => %{"status" => "500", "body_from" => %{"in" => "vars", "name" => var}}
    }

  defp choice(branches, otherwise \\ []),
    do: %{
      "type" => "choice",
      "branches" => Enum.map(branches, fn {w, s} -> %{"when" => w, "steps" => s} end),
      "otherwise" => otherwise
    }

  defp cascade(pipelines, request \\ @request) do
    {request, applied} =
      Enum.reduce_while(pipelines, {request, []}, fn pipeline, {request, applied} ->
        {next, one, continue?} = Runner.cascade_step(pipeline, request)
        acc = {next, applied ++ [one]}
        if continue?, do: {:cont, acc}, else: {:halt, acc}
      end)

    Runner.finish_cascade(request, applied)
  end

  defp head_then_body(pipeline, body) do
    head = Runner.run_request(pipeline, @request)
    {head, Runner.run_body([pipeline], :request_body, body, "application/json", head.exchange)}
  end

  describe "error.step" do
    test "names the failed step, its description and pipeline; templates read it" do
      p =
        pipeline("route", %{
          on_receive: [fail("nope", %{"status" => 409})],
          on_error: [respond("${error.status}", "${error.step.pipeline_name}/${error.step.id}")]
        })

      {request, _applied} = cascade([p])

      assert %{answer: %{status: 409, body: "route/refuse"}, error: %Error{} = error} =
               request.pipeline_result

      assert error.step == %{
               "id" => "refuse",
               "plugin" => "fail",
               "description" => "says no",
               "pipeline_id" => "route",
               "pipeline_name" => "route"
             }
    end

    test "an error condition reads a path inside it" do
      on_step = %{
        "type" => "error",
        "name" => "step",
        "path" => "plugin",
        "operator" => "equals",
        "value" => "fail"
      }

      p =
        pipeline("route", %{
          on_receive: [fail("nope")],
          on_error: [choice([{[on_step], [respond(418, "fail step")]}], [respond(500, "other")])]
        })

      {request, _applied} = cascade([p])
      assert request.pipeline_result.answer.status == 418
    end

    test "a called pipeline's failure keeps the callee's step", %{tenant: t} do
      cache(t, [stored(t, "inner", %{implementation: [fail("inner_failed")]})])

      p =
        pipeline(
          "outer",
          %{
            on_receive: [
              %{
                "plugin" => "call",
                "id" => "call-inner",
                "settings" => %{"pipeline_id" => "inner"}
              }
            ]
          },
          %{tenant_id: t}
        )

      capture_log(fn -> send(self(), {:r, Runner.run_request(p, @request)}) end)
      assert_received {:r, %{status: :error, error: %Error{} = error}}
      assert error.step_id == "call-inner"
      assert error.step["id"] == "refuse"
    end

    test "the caller's On error sees the Call step as the step, the callee's in error.step",
         %{tenant: t} do
      cache(t, [stored(t, "inner", %{implementation: [fail("inner_failed")]})])

      p =
        pipeline(
          "outer",
          %{
            on_receive: [
              %{
                "plugin" => "call",
                "id" => "call-inner",
                "settings" => %{"pipeline_id" => "inner"}
              }
            ],
            on_error: [respond(418, "${error.step_id} in ${error.step.id}")]
          },
          %{tenant_id: t}
        )

      {request, _applied} = cascade([p])
      assert request.pipeline_result.answer.status == 418
      assert request.pipeline_result.answer.body == "call-inner in refuse"
    end
  end

  describe "a shared On error in an earlier pipeline" do
    defp platform do
      pipeline(
        "platform",
        %{
          on_receive: [],
          on_error: [
            mark("handled", ~s("phase-free: " .. err.type .. " from " .. err.step.id)),
            respond_from("handled")
          ]
        },
        %{continue: true, priority: 10}
      )
    end

    test "one phase-neutral script handles a head-phase failure" do
      {request, _applied} = cascade([platform(), pipeline("api", %{on_receive: [fail("nope")]})])

      assert request.pipeline_result.answer.body == "phase-free: nope from refuse"
    end

    test "the same script handles a body-phase failure" do
      api = pipeline("api", %{on_receive: [body_failure()]})

      capture_log(fn ->
        send(
          self(),
          {:r,
           Runner.run_body(
             [platform(), api],
             :request_body,
             "{}",
             "application/json",
             Runner.exchange(@request)
           )}
        )
      end)

      assert_received {:r, result}
      assert result.status == :respond
      assert result.answer.body == "phase-free: script_error from explode"
    end
  end

  describe "a choice that waits for the body" do
    test "takes phase-neutral steps, which run in the body phase after the body step" do
      sections = %{
        on_receive: [
          body_step("size"),
          choice([{[], [mark("seen", "vars.size"), respond_from("seen")]}])
        ]
      }

      p = pipeline("api", sections)
      [_body, %{type: :choice, waits?: true, branches: [%{steps: [neutral, _]}]}] = p.flow.request
      assert neutral.needs == [:request_body]
      refute Map.has_key?(neutral, :stranded)

      {head, body} = head_then_body(p, ~s({"a":1}))
      assert head.status == :cont
      assert body.status == :respond
      assert body.answer.body == "7"
    end

    test "fails on a step that could not be prepared, which the head never visited (G5)" do
      unknown = %{"plugin" => "future_plugin", "settings" => %{}}
      sections = %{on_receive: [body_step("size"), choice([{[], [unknown, respond(200, "ok")]}])]}

      p = pipeline("api", sections)
      assert [_body, %{type: :choice, waits?: true}] = p.flow.request

      {head, body} = head_then_body(p, ~s({"a":1}))
      assert head.status == :cont
      refute body.status == :respond
      assert %Error{type: "step_unavailable"} = body.error
    end

    test "still strands a head-only step" do
      rewrite = %{
        "plugin" => "rewrite",
        "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x" => "1"}}]}
      }

      p = pipeline("api", %{on_receive: [body_step("size"), choice([{[], [rewrite]}])]})
      [_, %{branches: [%{steps: [stranded]}]}] = p.flow.request
      assert Map.has_key?(stranded, :stranded)
    end
  end

  test "at the top level a phase-neutral step after a body step runs after it" do
    p = pipeline("api", %{on_receive: [body_step("size"), mark("late", ~s("x"))]})
    [_, neutral] = p.flow.request
    assert neutral.needs == [:request_body]
    assert neutral.neutral?
    assert neutral.follows?
  end

  describe "a called pipeline's phase-neutral steps" do
    defp caller(t, sections),
      do: pipeline("caller", sections, %{tenant_id: t})

    defp call_shared,
      do: %{"plugin" => "call", "id" => "call-shared", "settings" => %{"pipeline_id" => "shared"}}

    # The called pipeline's variables are its own (spec 063 S3): what it
    # worked out comes back as its result, into the caller's `var`.
    defp call_shared_into(var),
      do:
        put_in(call_shared(), ["settings", "targets"], [
          %{"output" => "body", "to" => %{"in" => "vars", "name" => var}}
        ])

    defp return_var(var),
      do: %{"plugin" => "return", "settings" => %{"value" => "${var.#{var}}"}}

    test "run in the body phase when the Call is first reached there", %{tenant: t} do
      cache(t, [
        stored(t, "shared", %{
          implementation: [mark("from_shared", ~s("ran")), return_var("from_shared")]
        })
      ])

      p =
        caller(t, %{
          on_receive: [
            body_step("size"),
            choice([{[], [call_shared_into("from_shared"), respond_from("from_shared")]}])
          ]
        })

      {_head, body} = head_then_body(p, "{}")
      assert body.status == :respond
      assert body.answer.body == "ran"
    end

    test "run once, in the head, when the Call runs in both phases", %{tenant: t} do
      counting = %{
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => "return (vars.count or 0) + 1",
          "target" => %{"in" => "vars", "name" => "count"}
        }
      }

      cache(t, [stored(t, "shared", %{implementation: [counting, return_var("count")]})])

      p = caller(t, %{on_receive: [call_shared_into("count"), body_step("size")]})
      {head, body} = head_then_body(p, "{}")

      assert head.exchange.vars["count"] in [1, "1"]
      assert body.exchange.vars["count"] in [1, "1"]
    end
  end
end
