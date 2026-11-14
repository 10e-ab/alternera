defmodule AlterneraProxy.Pipelines.RunnerCallReturnPhasesTest do
  @moduledoc """
  A Call step runs in every phase of its side, and its callee is walked
  again in each. A callee that returned in the head phase has ended: the
  body phase does not walk it again, so none of its later steps run, and
  the caller keeps what it returned.

  The callees come from the engine's cache (`Pipelines.CallTargets`): each
  test has a tenant of its own.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.Runner

  @request %{
    method: "POST",
    host: "h",
    url: "http://h/",
    path: "/",
    headers: %{"content-type" => "application/json"}
  }

  setup do
    tenant = Ecto.UUID.generate()
    on_exit(fn -> :ets.delete(:pipelines_cache, {tenant, :pipelines}) end)
    %{tenant: tenant}
  end

  defp cache(tenant, pipelines),
    do: :ets.insert(:pipelines_cache, {{tenant, :pipelines}, pipelines})

  defp stored(tenant, id, implementation),
    do: %{
      id: id,
      name: id,
      tenant_id: tenant,
      enabled: true,
      before: [],
      implementation: implementation,
      after: [],
      on_error: []
    }

  defp caller(tenant, steps) do
    %{id: "caller", name: "caller", tenant_id: tenant}
    |> Map.merge(
      Runner.prepare(%{on_receive: steps}, %{tenant_id: tenant, pipeline_id: "caller"})
    )
  end

  defp call(id, pipeline_id, var),
    do: %{
      "id" => id,
      "plugin" => "call",
      "settings" => %{
        "pipeline_id" => pipeline_id,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => var}}]
      }
    }

  defp returns(value),
    do: %{"id" => "ret", "plugin" => "return", "settings" => %{"value" => value}}

  # A step of the body: it copies a field of the request body to the
  # callee's variable `late`.
  defp body_step,
    do: %{
      "id" => "late",
      "plugin" => "transform",
      "settings" => %{
        "source" => %{"in" => "request_body", "path" => "$.a"},
        "target" => %{"in" => "vars", "name" => "late"}
      }
    }

  # The head phase, then the body phase of the same exchange.
  defp run(p, body \\ ~s({"a":"x"})) do
    head = Runner.run_request(p, @request)

    {head,
     Runner.run_body([p], :request_body, body, "application/json", Runner.exchange(head.message))}
  end

  defp ids(result), do: result.outcomes |> List.flatten() |> flat_calls() |> Enum.map(& &1.id)

  defp flat_calls(outcomes),
    do: Enum.flat_map(outcomes, &[&1 | flat_calls(Map.get(&1, :calls, []))])

  test "a callee that returned on the head does not run its body steps", %{tenant: t} do
    cache(t, [stored(t, "early", [returns("done"), body_step()])])

    {head, body} = run(caller(t, [call("c", "early", "out")]))

    assert head.status == :cont
    assert body.status == :cont
    refute "late" in ids(head)
    refute "late" in ids(body)
    assert body.exchange.vars["out"] == "done"
  end

  test "a second Call of the same callee runs in full", %{tenant: t} do
    cache(t, [
      stored(t, "early", [returns("done"), body_step()]),
      stored(t, "plain", [body_step(), returns("${var.late}")])
    ])

    {_head, body} = run(caller(t, [call("c", "early", "out"), call("d", "plain", "again")]))

    assert body.status == :cont
    assert body.exchange.vars["out"] == "done"
    assert body.exchange.vars["again"] == "x"
  end

  test "a For each iteration leaves no return behind", %{tenant: t} do
    cache(t, [stored(t, "early", [returns("${input.item}")])])

    loop = %{
      "id" => "loop",
      "type" => "for_each",
      "settings" => %{
        "pipeline_id" => "early",
        "each" => %{"in" => "request_headers", "name" => "X-List"},
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
      }
    }

    request = put_in(@request.headers["X-List"], ~s(["a","b"]))
    head = Runner.run_request(caller(t, [loop]), request)

    assert head.status == :cont
    assert head.message.pipeline_vars["out"] == ["a", "b"]

    decisions = head.message.pipeline_state.decisions
    refute Enum.any?(Map.keys(decisions), &match?("call-return:" <> _, &1))
  end

  test "a callee without a Return runs its body steps", %{tenant: t} do
    cache(t, [stored(t, "plain", [body_step(), returns("${var.late}")])])

    {_head, body} = run(caller(t, [call("c", "plain", "out")]))

    assert "late" in ids(body)
    assert body.exchange.vars["out"] == "x"
  end
end
