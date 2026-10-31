defmodule AlterneraProxyWeb.PipelinesLive.FlowStateInlineOutcomesTest do
  @moduledoc "A run keeps a loop's steps under its iterations; the flow reads them from there."
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.PipelinesLive.FlowState

  defp step(path, outcome, extra \\ %{}),
    do: Map.merge(%{plugin: "script", path: path, outcome: outcome}, extra)

  defp loop(plugin, calls),
    do: %{plugin: plugin, path: "before/1", outcome: :called, calls: calls}

  test "finds them at any depth, in stored and recorded form" do
    inner = step("before/1/each/0", :applied)
    nested = loop("for_each", [%{outcome: :called, calls: [inner]}])
    nested = %{nested | path: "before/1/each/1"}

    inner_inner = %{
      "plugin" => "return",
      "path" => "before/1/each/1/each/0",
      "outcome" => "applied"
    }

    nested = put_in(nested.calls, [%{outcome: :called, calls: [inner_inner]}])

    run = [loop("for_each", [%{outcome: :called, calls: [inner, nested]}])]

    assert ["before/1", "before/1/each/0", "before/1/each/1", "before/1/each/1/each/0"] =
             run |> FlowState.with_inline_steps() |> Enum.map(&(&1[:path] || &1["path"]))
  end

  test "leaves a named callee's steps alone" do
    run = [loop("for_each", [%{outcome: :called, calls: [step("before/0", :applied)]}])]

    assert [_loop] = FlowState.with_inline_steps(run)
  end

  test "a Call's steps stay where they are" do
    run = [loop("call", [step("before/1/each/0", :applied)])]

    assert [_call] = FlowState.with_inline_steps(run)
  end
end
