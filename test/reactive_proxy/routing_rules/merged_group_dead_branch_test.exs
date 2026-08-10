defmodule ReactiveProxy.RoutingRules.MergedGroupDeadBranchTest do
  @moduledoc """
  Rules sharing an identical head are merged into one `do_match` clause whose
  body is a `cond`. When the group ends in a rule with no residual condition,
  that rule renders as `true ->` and already answers every request reaching the
  clause — so the generic `true -> nil` fallthrough appended after it could
  never run.

  Harmless, but the generated source is stored and shown in the UI, and a
  compiler whose stated goal is code that reads like it was written by hand
  should not emit branches the BEAM will never reach.
  """

  use ExUnit.Case, async: true

  alias ReactiveProxy.RoutingRules.RulesCompiler

  defp rule(attrs) do
    Map.merge(
      %{
        "id" => Ecto.UUID.generate(),
        "name" => "rule",
        "enabled" => true,
        "priority" => 100,
        "continue" => false,
        # Exact host, so the head proves it and the rule with no residual
        # condition really does compile to a bare `true ->` branch. A `*`
        # pattern is delegated to the matcher and would leave a body check.
        "host_pattern" => "example.com",
        "conditions" => [],
        "request_transformations" => [],
        "response_transformations" => []
      },
      attrs
    )
  end

  # Identical heads: same method + path. The first carries a residual condition
  # the head cannot prove (client_ip is not a head slot), so it renders as a
  # real check; the second has none and renders as `true ->`.
  defp merged_group_rules do
    [
      rule(%{
        "name" => "conditional",
        "priority" => 10,
        "conditions" => [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "equals", "value" => "/shared"},
          %{"type" => "client_ip", "operator" => "equals", "value" => "10.0.0.1"}
        ]
      }),
      rule(%{
        "name" => "unconditional",
        "priority" => 20,
        "conditions" => [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "equals", "value" => "/shared"}
        ]
      })
    ]
  end

  defp compile(rules) do
    {:ok, result} =
      RulesCompiler.compile_rules(Ecto.UUID.generate(), rules, version: 1, include_source: true)

    result
  end

  defp cond_blocks(source) do
    source
    |> String.split("cond do")
    |> tl()
    |> Enum.map(fn block -> block |> String.split("\n    end") |> hd() end)
  end

  test "a merged group ending in an unconditional rule emits no unreachable branch" do
    %{source: source} = compile(merged_group_rules())

    blocks = cond_blocks(source)
    assert blocks != [], "expected the identical heads to merge into a cond"

    for block <- blocks do
      trues = block |> String.split("true ->") |> length() |> Kernel.-(1)

      assert trues <= 1,
             "generated cond has more than one `true ->` branch, so one is dead:\n#{block}"
    end
  end

  defp matched_names(module, request) do
    case module.evaluate_cascade(request) do
      nil -> []
      {_transformed, matched} -> Enum.map(matched, & &1.rule_name)
    end
  end

  test "dropping the fallthrough does not change which rule matches" do
    %{module_name: module} = compile(merged_group_rules())

    matching = %{
      method: "GET",
      path: "/shared",
      host: "example.com",
      headers: %{},
      query_string: "",
      scheme: "https",
      client_ip: "10.0.0.1"
    }

    assert matched_names(module, matching) == ["conditional"]

    # The residual condition fails, so the unconditional sibling answers.
    assert matched_names(module, %{matching | client_ip: "10.0.0.2"}) == ["unconditional"]

    # A request the shared head rejects still falls through to no match.
    assert matched_names(module, %{matching | path: "/other"}) == []
  end
end
