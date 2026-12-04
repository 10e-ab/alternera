defmodule AlterneraWeb.Components.ConditionEditorCallerTypesTest do
  @moduledoc """
  The caller conditions (`caller_group`, `caller_scope`) are offered by the
  match and the branches, and the tests editor leaves them out.
  """
  use ExUnit.Case, async: true

  alias AlterneraWeb.Components.ConditionEditor

  defp types(list), do: Enum.map(list, &elem(&1, 1))

  test "the match and the branches offer both" do
    assert {"Caller Scope", "caller_scope"} in ConditionEditor.match_types()
    assert "caller_group" in types(ConditionEditor.match_types())
    assert "caller_scope" in types(ConditionEditor.node_types("request"))

    assert ConditionEditor.default_condition("caller_scope", "name") ==
             %{"type" => "caller_scope", "value" => ""}
  end

  test "each can be left out on its own" do
    offered = types(ConditionEditor.match_types(caller_scope: false))
    assert "caller_group" in offered
    refute "caller_scope" in offered
  end
end
