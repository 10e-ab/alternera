defmodule AlterneraWeb.Components.ConditionEditorClientTypesTest do
  @moduledoc """
  The client conditions (`client_group`, `client_scope`) are offered by the
  match and the branches, and the tests editor leaves them out.
  """
  use ExUnit.Case, async: true

  alias AlterneraWeb.Components.ConditionEditor

  defp types(list), do: Enum.map(list, &elem(&1, 1))

  test "the match and the branches offer both" do
    assert {"Client Scope", "client_scope"} in ConditionEditor.match_types()
    assert "client_group" in types(ConditionEditor.match_types())
    assert "client_scope" in types(ConditionEditor.node_types("request"))

    assert ConditionEditor.default_condition("client_scope", "name") ==
             %{"type" => "client_scope", "value" => ""}
  end

  test "each can be left out on its own" do
    offered = types(ConditionEditor.match_types(client_scope: false))
    assert "client_group" in offered
    refute "client_scope" in offered
  end
end
