defmodule AlterneraProxyWeb.ExportLive.SelectionTest do
  @moduledoc """
  What the Export page's ticks export: a called pipeline comes along with
  its caller, at any depth, unless it is unticked; a group ticks all of
  its items, or unticks them when all are ticked.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.ExportLive.Selection

  defp pipeline(id, host, opts \\ []) do
    %{
      id: id,
      name: String.upcase(id),
      host_pattern: host,
      labels: Keyword.get(opts, :labels, %{}),
      private: Keyword.get(opts, :private, false),
      enabled: true
    }
  end

  # a calls b, b calls c; d calls nothing.
  defp selection do
    %{
      pipelines: [
        pipeline("a", "x.test"),
        pipeline("b", "*", private: true),
        pipeline("c", "*", private: true),
        pipeline("d", "y.test")
      ],
      tests: [%{id: "t1", name: "T1", host_pattern: "x.test", labels: %{}}],
      recipes: [%{id: "r1", title: "R1"}],
      schemas: [%{id: "s1", name: "orders/Order"}],
      sections: ["masking", "recording"]
    }
    |> Selection.new([])
    |> Map.put(:calls, %{"a" => ["b"], "b" => ["c"], "c" => [], "d" => []})
  end

  defp click(state, event, params \\ %{}) do
    {:ok, state} = Selection.handle(event, params, state)
    state
  end

  test "a ticked pipeline brings what it calls, at any depth, marked with its callers" do
    state = click(selection(), "pick_pipeline", %{"id" => "a"})

    assert Selection.included(state) == MapSet.new(["a", "b", "c"])
    assert Selection.called_by(state) == %{"b" => ["A"], "c" => ["B"]}
    assert Selection.missing_calls(state) == []
  end

  test "an unticked called pipeline is left out, with what it called, and the call is named" do
    state =
      selection()
      |> click("pick_pipeline", %{"id" => "a"})
      |> click("pick_pipeline", %{"id" => "b"})

    assert Selection.included(state) == MapSet.new(["a"])
    assert Selection.missing_calls(state) == [{"A", "B"}]

    state = click(state, "pick_pipeline", %{"id" => "b"})
    assert Selection.included(state) == MapSet.new(["a", "b", "c"])
  end

  test "a group ticks every pipeline under it, and unticks them when all are ticked" do
    state = selection()
    # host groups: "*" (b, c), "x.test" (a), "y.test" (d)
    state = click(state, "pick_pipeline_group", %{"path" => "host=*"})
    assert Selection.included(state) == MapSet.new(["b", "c"])

    state = click(state, "pick_pipeline_group", %{"path" => "host=*"})
    assert Selection.included(state) == MapSet.new()
  end

  test "tick all, tests, recipes and settings sections" do
    state =
      selection()
      |> click("pick_pipelines_all")
      |> click("pick_test", %{"id" => "t1"})
      |> click("pick_recipes_all")
      |> click("pick_section", %{"section" => "masking"})

    assert MapSet.size(Selection.included(state)) == 4
    assert state.tests_picked == MapSet.new(["t1"])
    assert state.recipes_picked == MapSet.new(["r1"])
    assert state.sections_picked == MapSet.new(["masking"])
    refute Selection.empty?(state)

    state = click(state, "select_nothing")
    assert Selection.empty?(state)

    state = click(state, "pick_schema", %{"id" => "s1"})
    assert state.schemas_picked == MapSet.new(["s1"])
    refute Selection.empty?(state)
    state = click(state, "pick_schemas_all")
    assert state.schemas_picked == MapSet.new()

    state = click(state, "select_everything")
    assert state.sections_picked == MapSet.new(["masking", "recording"])
    assert state.schemas_picked == MapSet.new(["s1"])
  end

  test "the plain variables' values are on until unticked" do
    state = selection()
    assert state.variable_values
    refute click(state, "variable_values").variable_values
  end
end
