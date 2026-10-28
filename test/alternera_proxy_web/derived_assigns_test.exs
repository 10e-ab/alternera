defmodule AlterneraProxyWeb.DerivedAssignsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.DerivedAssigns

  defp sum(assigns), do: assigns.a + assigns.b

  test "a changed dependency marks the derived value changed" do
    assigns = %{a: 1, b: 2, __changed__: %{a: true}}

    result = DerivedAssigns.derive(assigns, :sum, [:a, :b], &sum/1)

    assert result.sum == 3
    assert Phoenix.Component.changed?(result, :sum)
  end

  test "no changed dependency puts the value in without marking it changed" do
    assigns = %{a: 1, b: 2, other: :x, __changed__: %{other: true}}

    result = DerivedAssigns.derive(assigns, :sum, [:a, :b], &sum/1)

    # The value is current, so an expression re-rendered for another reason
    # reads it correctly; it just does not force its own re-render.
    assert result.sum == 3
    refute Phoenix.Component.changed?(result, :sum)
    assert result.__changed__ == %{other: true}
  end

  test "the first render, where nothing is tracked yet, renders the value" do
    assigns = %{a: 1, b: 2, __changed__: nil}

    result = DerivedAssigns.derive(assigns, :sum, [:a, :b], &sum/1)

    assert result.sum == 3
    assert Phoenix.Component.changed?(result, :sum)
  end
end
