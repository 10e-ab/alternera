defmodule AlterneraProxy.Plugins.ScriptPipelineCallResultTest do
  @moduledoc """
  Lua `pipeline.call(name, inputs)` (spec 056 S4,
  `contracts/call-inputs-return.md` case 9, FR-066): the table of inputs
  is the callee's `input`, and the call returns the callee's result, or
  `true` when it has none, so `if pipeline.call(...)` keeps working. A
  callee script reads its inputs as the global `input`.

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
      name: "erp · get item",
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

  defp run(tenant, source) do
    p =
      %{id: "caller", name: "caller", tenant_id: tenant}
      |> Map.merge(
        Runner.prepare(%{before: [script("s", source, "out")]}, %{
          tenant_id: tenant,
          pipeline_id: "caller"
        })
      )

    result = Runner.run_request(p, @request)
    assert result.status == :cont, "the script failed: #{inspect(Map.get(result, :error))}"
    result.message.pipeline_vars["out"]
  end

  defp return_value(template),
    do: %{"id" => "return", "plugin" => "return", "settings" => %{"value" => template}}

  test "the inputs reach the callee and its Return is the result", %{tenant: t} do
    cache(t, [callee(t, [return_value("part ${input.item_number}")])])

    assert run(t, ~s|return pipeline.call("erp · get item", {item_number = "AB-12"})|) ==
             "part AB-12"
  end

  test "a callee script reads the global input; its value is the result", %{tenant: t} do
    cache(t, [callee(t, [script("canonical", ~s|return "got " .. input.item_number|, "unused")])])

    assert run(t, ~s|return pipeline.call("part-id", {item_number = "AB-12"})|) == "got AB-12"
  end

  test "a JSON result reads as a table", %{tenant: t} do
    cache(t, [
      callee(t, [
        script("canonical", ~s|return {part = input.item_number, qty = 2}|, "unused")
      ])
    ])

    assert run(
             t,
             ~s|local r = pipeline.call("part-id", {item_number = "AB-12"}) return r.part .. "x" .. r.qty|
           ) == "AB-12x2"
  end

  test "with no result, true", %{tenant: t} do
    rewrite = %{
      "id" => "stamp",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "1"}}]}
    }

    cache(t, [callee(t, [rewrite])])

    assert run(t, ~s|return tostring(pipeline.call("part-id", {item_number = "AB-12"}))|) ==
             "true"
  end

  # The callee's steps record their own reductions; the calling step's are
  # its own work, its sandbox process's included, and not the callee's
  # (`Plugin.Provisional.Reductions`), as its time is.
  test "the calling step's reductions leave out the pipeline it called", %{tenant: t} do
    spin = "local n = 0\nfor i = 1, 40000 do n = n + i end\nreturn tostring(n)"
    cache(t, [callee(t, [script("spin", spin, "unused")])])

    p =
      %{id: "caller", name: "caller", tenant_id: t}
      |> Map.merge(
        Runner.prepare(
          %{before: [script("s", ~s|return tostring(pipeline.call("part-id"))|, "out")]},
          %{tenant_id: t, pipeline_id: "caller"}
        )
      )

    assert %{status: :cont, outcomes: [caller]} = Runner.run_request(p, @request)

    callee_reductions = caller |> Map.get(:calls) |> nested_reductions()
    assert callee_reductions >= 40_000
    assert is_integer(caller.reductions) and caller.reductions > 0
    assert caller.reductions < callee_reductions
  end

  defp nested_reductions(outcomes) when is_list(outcomes),
    do: outcomes |> Enum.map(&nested_reductions/1) |> Enum.sum()

  defp nested_reductions(%{} = outcome),
    do:
      (Map.get(outcome, :reductions) || 0) +
        nested_reductions(Map.get(outcome, :steps) || []) +
        nested_reductions(Map.get(outcome, :calls) || [])

  test "an input not passed reads as nil in the callee", %{tenant: t} do
    cache(t, [
      callee(t, [
        script(
          "canonical",
          ~s|return input.item_number == nil and "missing" or "given"|,
          "unused"
        )
      ])
    ])

    assert run(t, ~s|return pipeline.call("part-id")|) == "missing"
  end
end
