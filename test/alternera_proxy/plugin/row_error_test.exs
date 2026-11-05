defmodule AlterneraProxy.Plugin.RowErrorTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.RowError

  doctest RowError

  test "reads the row of any label, after at most one plugin name" do
    assert {1, "page is passed twice"} = RowError.parse("input 2: page is passed twice", "input")
    assert {0, "x"} = RowError.parse("For each: input 1: x", "input")

    assert {2, "it needs from (a place) or value"} =
             RowError.parse("Set value 3: it needs from (a place) or value", "Set value")

    assert {0, "x"} = RowError.parse("Store: To row 1 (body · k): x", "To row")
  end

  test "is nil for another label, another wording or no text" do
    assert RowError.parse("Call: To row 1: x", "input") == nil
    assert RowError.parse("Call: input page: x", "input") == nil
    assert RowError.parse("Call: the input 1: x", "input") == nil
    assert RowError.parse("input 0: x", "input") == nil
    assert RowError.parse(:error, "input") == nil
  end
end
