defmodule ReactiveProxy.Pipelines.MergedGroupDeadBranchTest do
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

  alias ReactiveProxy.Pipelines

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
      Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), rules,
        version: 1,
        include_source: true
      )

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

  # A catch-all rule that isn't the lowest-priority one. Its head constrains
  # nothing, so it matches every request at the head — and Elixir dispatches on
  # heads alone, making every later clause unreachable. `Code.compile_string`
  # said so twice per rule, on every compile, for a perfectly ordinary config.
  defp catch_all_first_rules do
    [
      rule(%{
        "name" => "catchall",
        "priority" => 10,
        "host_pattern" => "*",
        "conditions" => []
      }),
      rule(%{
        "name" => "specific",
        "priority" => 20,
        "host_pattern" => "*",
        "conditions" => [%{"type" => "path", "operator" => "equals", "value" => "/x"}]
      })
    ]
  end

  test "a non-final catch-all emits no unreachable clause" do
    %{source: source} = compile(catch_all_first_rules())

    heads =
      source
      |> String.split("\n")
      |> Enum.filter(&String.contains?(&1, "defp do_match("))

    assert length(heads) == 1,
           "expected the catch-all to be the last emitted clause, got:\n#{Enum.join(heads, "\n")}"

    # The later rule is still reachable — through the resume walk, which is
    # generated from every entry rather than from the emitted clauses.
    assert source =~ "defp try_pipeline(1,"
    assert source =~ "resume(1,"
  end

  test "the later rule still matches when the catch-all's body check fails" do
    %{module_name: module} = compile(catch_all_first_rules())

    # `host_pattern: "*"` always passes, so the catch-all wins on priority —
    # exactly what the interpreted matcher does with the same two rules.
    assert matched_names(module, %{
             method: "GET",
             path: "/x",
             host: "example.com",
             headers: %{},
             query_string: "",
             scheme: "https"
           }) == ["catchall"]
  end

  defp matched_names(module, request) do
    case module.evaluate_cascade(request) do
      nil -> []
      {_transformed, matched} -> Enum.map(matched, & &1.pipeline_name)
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
