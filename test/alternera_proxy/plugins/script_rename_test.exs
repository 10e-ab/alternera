defmodule AlterneraProxy.Plugins.ScriptRenameTest do
  @moduledoc """
  `Plugins.Script.rename/4` (`Script.Rename`): a script's reads follow a
  rename in its code; strings and comments stay; a script that declares
  the table's name itself, or does not read the same afterwards, is
  `:unknown`.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugins.Script

  defp rename(source, kind, old, new) do
    case Script.rename(%{"source" => source, "language" => "lua"}, kind, old, new) do
      {:ok, %{"source" => renamed, "language" => "lua"}} -> {:ok, renamed}
      :unknown -> :unknown
    end
  end

  test "a step's reads in code follow, both forms" do
    assert rename(
             ~s|return steps.calc.body .. steps["calc"].status .. steps.calculate.body|,
             :step,
             "calc",
             "price"
           ) ==
             {:ok, ~s|return steps.price.body .. steps["price"].status .. steps.calculate.body|}

    assert rename("return steps.calc.body", :step, "calc", "the-price") ==
             {:ok, ~s|return steps["the-price"].body|}
  end

  test "a string literal and a comment stay as they are" do
    source =
      ~s|-- reads steps.calc\nlocal label = "steps.calc"\nreturn label .. steps.calc.body --[[ steps.calc ]]|

    assert rename(source, :step, "calc", "price") ==
             {:ok,
              ~s|-- reads steps.calc\nlocal label = "steps.calc"\nreturn label .. steps.price.body --[[ steps.calc ]]|}
  end

  test "a script with its own local of the table's name is unknown" do
    assert rename("local steps = {calc = 1}\nreturn steps.calc", :step, "calc", "price") ==
             :unknown

    assert rename(
             "local function f(input) return input.id end\nreturn f({})",
             :input,
             "id",
             "key"
           ) ==
             :unknown

    assert rename("for _, vars in ipairs({}) do end\nreturn vars.a", :var, "a", "b") == :unknown
  end

  test "a script reaching steps by a computed name, or not parsing, is unknown" do
    assert rename(
             "local k = 'calc'\nreturn steps[k].body .. steps.calc.body",
             :step,
             "calc",
             "price"
           ) ==
             :unknown

    assert rename("return steps.calc.body (", :step, "calc", "price") == :unknown
  end

  test "a read the patterns miss makes it unknown" do
    assert rename("return steps[ [[calc]] ].body", :step, "calc", "price") == :unknown
  end

  test "inputs, context, variables and stores" do
    assert rename(~s|return input.id .. input["id"]|, :input, "id", "item_id") ==
             {:ok, ~s|return input.item_id .. input["item_id"]|}

    assert rename(~s|return context.tier .. context['tier']|, :context, "tier", "plan") ==
             {:ok, ~s|return context.plan .. context["plan"]|}

    assert rename(~s|vars.total = vars["total"] + 1\nreturn vars.totals|, :var, "total", "sum") ==
             {:ok, ~s|vars.sum = vars["sum"] + 1\nreturn vars.totals|}

    assert rename(
             ~s|store.put("carts", "k", 1)\nreturn store.get('carts', "carts")|,
             :store,
             "carts",
             "baskets"
           ) ==
             {:ok, ~s|store.put("baskets", "k", 1)\nreturn store.get('baskets', "carts")|}
  end

  test "a variable named in a string is read to the variables' finder: unknown" do
    assert rename(~s|return vars.a .. "vars.a"|, :var, "a", "b") == :unknown
  end

  test "a kind the script does not read by name, and settings with no script" do
    assert rename("return 1", :inner, "a", "b") == :unknown

    assert Script.rename(%{"mode" => "full_body"}, :step, "a", "b") ==
             {:ok, %{"mode" => "full_body"}}
  end
end
