defmodule AlterneraProxy.Pipelines.RunnerRelayedCallsTest do
  @moduledoc """
  A step that runs in a task of its own (`run_in_task?`, as the JavaScript
  and Lua 5.4 steps do) gets a `pipeline.call` handle that names the
  runner instead of holding its frame (`Runner`'s `relayed_calls/3`): its
  calls run in the runner's process, which keeps the frame, and the step
  goes on from the exchange they left, as an inline step does. The
  request's runner-only keys (the prepared callees) stay off the message
  the steps get and come back on the result's message.

  The callee comes from the engine's cache (`Pipelines.CallTargets`): each
  test has a tenant of its own.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner

  @request %{method: "GET", host: "h", url: "http://h/", path: "/", headers: %{}}

  setup do
    tenant = "tenant-#{System.unique_integer([:positive])}"
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)
    %{tenant: tenant}
  end

  defp cache(tenant, pipelines),
    do: :ets.insert(:pipelines_cache, {{tenant, :pipelines}, pipelines})

  defp callee(tenant, steps),
    do: %{
      id: "part-id",
      name: "get part",
      tenant_id: tenant,
      before: [],
      implementation: steps,
      after: [],
      on_error: []
    }

  defp script(id, source, var),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => source,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => var}}]
      }
    }

  defp stamp,
    do: %{
      "id" => "stamp",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "1"}}]}
    }

  # The caller with its step `s` run in a task, as a `run_in_task: true`
  # plugin's is.
  defp caller(tenant, source) do
    %{id: "caller", name: "caller", tenant_id: tenant}
    |> Map.merge(
      Runner.prepare(%{before: [script("s", source, "out")]}, %{
        tenant_id: tenant,
        pipeline_id: "caller"
      })
    )
    |> in_task()
  end

  defp in_task(%{id: "s", module: _} = step), do: Map.put(step, :run_in_task?, true)
  defp in_task(%{__struct__: _} = struct), do: struct
  defp in_task(%{} = map), do: Map.new(map, fn {k, v} -> {k, in_task(v)} end)
  defp in_task(list) when is_list(list), do: Enum.map(list, &in_task/1)
  defp in_task(other), do: other

  test "a step in a task calls a pipeline and gets its result", %{tenant: t} do
    cache(t, [callee(t, [script("canonical", ~s|return "got " .. input.n|, "unused")])])

    result =
      Runner.run_request(caller(t, ~s|return pipeline.call("part-id", {n = "7"})|), @request)

    assert result.status == :cont, "the step failed: #{inspect(Map.get(result, :error))}"
    assert result.message.pipeline_vars["out"] == "got 7"
  end

  test "the step goes on from the exchange its calls left, their outcomes under it",
       %{tenant: t} do
    cache(t, [callee(t, [stamp()])])

    result =
      Runner.run_request(
        caller(t, ~s|pipeline.call("part-id") pipeline.call("part-id") return "done"|),
        @request
      )

    assert result.status == :cont, "the step failed: #{inspect(Map.get(result, :error))}"
    assert result.message.pipeline_vars["out"] == "done"

    assert Enum.any?(result.message.headers, fn {k, v} ->
             String.downcase(k) == "x-part" and v == "1"
           end)

    assert [%{calls: [_first, _second]}] = result.outcomes
  end

  test "a failing callee is the call's error in the step", %{tenant: t} do
    fail = %{
      "id" => "fail",
      "plugin" => "fail",
      "settings" => %{"type" => "no_part", "message" => "no such part"}
    }

    cache(t, [callee(t, [fail])])

    source = ~s|local ok, err = pcall(pipeline.call, "part-id") return ok and "ok" or "failed"|
    result = Runner.run_request(caller(t, source), @request)

    assert result.status == :cont, "the step failed: #{inspect(Map.get(result, :error))}"
    assert result.message.pipeline_vars["out"] == "failed"
  end

  # In a body phase the reply carries the body the callee left unread, and
  # the step's task reads it (`read_call_reply/1`): the script sees the
  # callee's body and content type.
  test "in a body phase, a step in a task reads the body its call left", %{tenant: t} do
    vendor = %{
      "id" => "vendor",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return '{"a":1}', 'application/vnd.api+json'|
      }
    }

    cache(t, [callee(t, [vendor])])

    p =
      %{id: "caller", name: "caller", tenant_id: t}
      |> Map.merge(
        Runner.prepare(
          %{
            before: [
              %{
                "id" => "s",
                "plugin" => "script",
                "settings" => %{
                  "language" => "lua",
                  "source" =>
                    ~s[pipeline.call("part-id") return req.body .. "|" .. req.content_type]
                }
              }
            ]
          },
          %{tenant_id: t, pipeline_id: "caller"}
        )
      )
      |> in_task()

    result = Runner.run_body([p], :request_body, "x", "text/plain", Runner.exchange(@request))

    assert result.body == ~s({"a":1}|application/vnd.api+json)
  end

  test "the runner-only request keys come back on the result's message", %{tenant: t} do
    cache(t, [callee(t, [stamp()])])
    targets = %{marker: :kept}

    result =
      Runner.run_request(
        caller(t, ~s|return "x"|),
        Map.put(@request, :pipeline_call_targets, targets)
      )

    assert result.status == :cont
    assert result.message.pipeline_call_targets == targets
    refute Map.has_key?(result.exchange.request, :pipeline_call_targets)
  end
end
