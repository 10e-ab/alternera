defmodule Alternera.Pipelines.RanPipelinesTest do
  @moduledoc """
  `RanPipelines.tree/1`: the recorded calls of an exchange's executions as a
  tree, through loops, scripts, inline scopes and later phases.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.RanPipelines

  defp execution(id, order, steps, summary \\ %{}) do
    %{
      pipeline_id: id,
      pipeline: %{name: "name-" <> id},
      summary: Map.merge(%{"pipeline_order" => order, "steps" => steps}, summary)
    }
  end

  defp entry(plugin, id, calls, summary \\ %{}) do
    %{
      "path" => "#{plugin}-#{id}",
      "plugin" => plugin,
      "outcome" => "applied",
      "summary" => Map.merge(%{"pipeline_id" => id, "pipeline_name" => "name-" <> id}, summary),
      "calls" => calls
    }
  end

  defp outline(tree), do: Enum.map(tree, &{&1.id, outline(&1.called)})

  test "calls nest, and the executions stand in the order they ran" do
    inner = execution("b", 2, [entry("call", "c", [entry("call", "d", [])])])
    outer = execution("a", 1, [])
    tree = RanPipelines.tree([inner, outer])
    assert outline(tree) == [{"a", []}, {"b", [{"c", [{"d", []}]}]}]
    assert RanPipelines.count(tree) == 4
  end

  test "a loop's iterations and a pipeline called twice are one entry" do
    iteration = &entry("for_each", "c", [entry("call", &2, [])], %{"item" => &1})
    loop = entry("for_each", "c", [iteration.(0, "d"), iteration.(1, "e")])
    again = entry("call", "c", [])

    assert outline(RanPipelines.tree([execution("a", 1, [loop, again])])) ==
             [{"a", [{"c", [{"d", []}, {"e", []}]}]}]
  end

  test "a loop over nothing called nothing" do
    assert outline(RanPipelines.tree([execution("a", 1, [entry("for_each", "c", [])])])) ==
             [{"a", []}]
  end

  test "a script's calls are its pipeline's, and so are an inline scope's steps" do
    script = %{
      "plugin" => "script",
      "outcome" => "applied",
      "calls" => [%{entry("script", "c", []) | "outcome" => "called"}]
    }

    scope = entry("call", "a", [entry("call", "d", [])], %{"inline" => true})

    assert outline(RanPipelines.tree([execution("a", 1, [script, scope])])) ==
             [{"a", [{"c", []}, {"d", []}]}]
  end

  test "a call made in a later phase is found, and a draft is told from what is served" do
    call = entry("call", "c", [])
    drafted = entry("call", "d", [], %{"draft_run" => true})
    call = Map.put(call, "response", %{"outcome" => "applied", "calls" => [drafted]})

    assert [%{draft?: true, called: [%{draft?: false, called: [%{id: "d", draft?: true}]}]}] =
             RanPipelines.tree([execution("a", 1, [call], %{"draft_run" => true})])
  end
end
