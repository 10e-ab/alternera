defmodule AlterneraProxyWeb.PipelinesLive.EditorTreeStepsBeforeTest do
  @moduledoc """
  `EditorTree.steps_before/2`: the steps whose outputs a node may read,
  in flow order across Before, Implementation and After (a step in an
  earlier Choice branch counts, a container's own steps do not), and for
  On error every flow step plus the On error steps before it.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.PipelinesLive.EditorTree

  defp step(key), do: %{kind: :step, key: key}

  defp choice(key, branch_steps),
    do: %{
      kind: :choice,
      key: key,
      branches: [%{key: key <> "-b", steps: branch_steps}],
      otherwise: nil
    }

  defp keys(nodes), do: Enum.map(nodes, & &1.key)

  setup do
    sections = %{
      "before" => [step("b1"), choice("c1", [step("in-branch")]), step("b2")],
      "implementation" => [step("i1")],
      "after" => [step("a1")],
      "on_error" => [step("e1"), step("e2")]
    }

    {:ok, sections: sections}
  end

  test "a flow step reads the steps before it across sections", %{sections: sections} do
    assert keys(EditorTree.steps_before(sections, "b1")) == []
    assert keys(EditorTree.steps_before(sections, "b2")) == ["b1", "in-branch"]
    assert keys(EditorTree.steps_before(sections, "a1")) == ["b1", "in-branch", "b2", "i1"]
  end

  test "a container's conditions read the steps before it, not its own", %{sections: sections} do
    assert keys(EditorTree.steps_before(sections, "c1")) == ["b1"]
  end

  test "On error reads every flow step and its own earlier steps", %{sections: sections} do
    assert keys(EditorTree.steps_before(sections, "e2")) ==
             ["b1", "in-branch", "b2", "i1", "a1", "e1"]

    assert EditorTree.steps_before(sections, "nope") == []
  end
end
