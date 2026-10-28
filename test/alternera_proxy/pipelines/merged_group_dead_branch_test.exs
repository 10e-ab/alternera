defmodule AlterneraProxy.Pipelines.MergedGroupDeadBranchTest do
  @moduledoc """
  Pipelines sharing an identical head are merged into one `do_match` clause whose
  body is a `cond`. When the group ends in a pipeline with no residual condition,
  that pipeline renders as `true ->` and already answers every request reaching the
  clause — so the generic `true -> nil` fallthrough appended after it could
  never run.

  Harmless, but the generated source is stored and shown in the UI, and a
  compiler whose stated goal is code that reads like it was written by hand
  should not emit branches the BEAM will never reach.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines

  defp pipeline(attrs) do
    Map.merge(
      %{
        "id" => Ecto.UUID.generate(),
        "name" => "pipeline",
        "enabled" => true,
        "priority" => 100,
        "continue" => false,
        # A host the head proves, so the pipeline with no residual condition
        # really does compile to a bare `true ->` branch.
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
  defp merged_group_pipelines do
    [
      pipeline(%{
        "name" => "conditional",
        "priority" => 10,
        "conditions" => [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "equals", "value" => "/shared"},
          %{"type" => "client_ip", "operator" => "equals", "value" => "10.0.0.1"}
        ]
      }),
      pipeline(%{
        "name" => "unconditional",
        "priority" => 20,
        "conditions" => [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "equals", "value" => "/shared"}
        ]
      })
    ]
  end

  defp compile(pipelines) do
    {:ok, result} =
      Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), pipelines,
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

  test "a merged group ending in an unconditional pipeline emits no unreachable branch" do
    %{source: source} = compile(merged_group_pipelines())

    blocks = cond_blocks(source)
    assert blocks != [], "expected the identical heads to merge into a cond"

    for block <- blocks do
      trues = block |> String.split("true ->") |> length() |> Kernel.-(1)

      assert trues <= 1,
             "generated cond has more than one `true ->` branch, so one is dead:\n#{block}"
    end
  end

  # A catch-all pipeline that isn't the lowest-priority one. Its head constrains
  # nothing, so it matches every request at the head — and Elixir dispatches on
  # heads alone, making every later clause unreachable. Its client_ip
  # condition is not a head slot, so the clause keeps a body check that can
  # fail and the later pipeline stays reachable through the resume walk (a
  # `*.suffix` host no longer does that: the head proves it). `Code.compile_string`
  # said so twice per pipeline, on every compile, for a perfectly ordinary config.
  defp catch_all_first_pipelines do
    [
      pipeline(%{
        "name" => "catchall",
        "priority" => 10,
        "host_pattern" => "*",
        "conditions" => [%{"type" => "client_ip", "operator" => "equals", "value" => "10.0.0.1"}]
      }),
      pipeline(%{
        "name" => "specific",
        "priority" => 20,
        "host_pattern" => "*",
        "conditions" => [%{"type" => "path", "operator" => "equals", "value" => "/x"}]
      })
    ]
  end

  test "a non-final catch-all emits no unreachable clause" do
    %{source: source} = compile(catch_all_first_pipelines())

    heads =
      source
      |> String.split("\n")
      |> Enum.filter(&String.contains?(&1, "defp do_match("))

    assert length(heads) == 1,
           "expected the catch-all to be the last emitted clause, got:\n#{Enum.join(heads, "\n")}"

    # The later pipeline is still reachable — through the resume walk, which is
    # generated from every entry rather than from the emitted clauses.
    assert source =~ "defp try_pipeline(1,"
    assert source =~ "resume(1,"
  end

  test "the later pipeline still matches when the catch-all's body check fails" do
    %{module_name: module} = compile(catch_all_first_pipelines())

    request = %{
      method: "GET",
      path: "/x",
      host: "example.com",
      headers: %{},
      query_string: "",
      scheme: "https",
      client_ip: "10.0.0.1"
    }

    # The client_ip check passes, so the catch-all wins on priority — exactly
    # what the interpreted matcher does with the same two pipelines.
    assert matched_names(module, request) == ["catchall"]

    # It fails, and the resume walk reaches the later pipeline.
    assert matched_names(module, %{request | client_ip: "10.0.0.2"}) == ["specific"]
  end

  defp matched_names(module, request) do
    case module.evaluate_cascade(request) do
      nil -> []
      {_transformed, matched} -> Enum.map(matched, & &1.name)
    end
  end

  test "dropping the fallthrough does not change which pipeline matches" do
    %{module_name: module} = compile(merged_group_pipelines())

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
