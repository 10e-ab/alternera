defmodule AlterneraProxyWeb.Components.ConditionEditorWrapperInputTest do
  @moduledoc """
  A wrapper reads its inner parameters with the `input` condition of a
  branch or catch (`ConditionEditor`, spec 059 Q10): the `provided` type
  is gone, and `input` is offered on every side, the response side
  included.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.Components.ConditionEditor

  test "no side offers a provided condition" do
    for side <- ~w(request answer response on_error) do
      refute Enum.any?(ConditionEditor.node_types(side), &(elem(&1, 1) == "provided")),
             side
    end

    refute Enum.any?(ConditionEditor.match_types(), &(elem(&1, 1) == "provided"))
  end

  test "the input condition is offered where a wrapper reads after its Continue" do
    for side <- ~w(response on_error) do
      assert {"Input", "input"} in ConditionEditor.node_types(side), side
    end
  end
end
