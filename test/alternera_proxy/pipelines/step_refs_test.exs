defmodule AlterneraProxy.Pipelines.StepRefsTest do
  @moduledoc "`StepRefs.rename/3`: what points at a step follows it to its new id."
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.StepRefs

  test "a step output location and a step condition follow the rename" do
    settings = %{
      "values" => [
        %{
          "to" => %{"in" => "vars", "name" => "a"},
          "from" => %{"in" => "steps", "id" => "calc", "output" => "body"}
        },
        %{
          "to" => %{"in" => "vars", "name" => "b"},
          "from" => %{"in" => "steps", "id" => "other", "output" => "body"}
        }
      ]
    }

    renamed = StepRefs.rename(settings, "calc", "price")

    assert get_in(renamed, ["values", Access.at(0), "from", "id"]) == "price"
    assert get_in(renamed, ["values", Access.at(1), "from", "id"]) == "other"

    condition = %{"type" => "step", "id" => "calc", "output" => "status", "operator" => "equals"}
    assert StepRefs.rename(condition, "calc", "price")["id"] == "price"
  end

  test "templates and a script's reads follow; longer names and other steps do not" do
    text = "${steps.calc.body.total} ${steps.calc} ${steps.calculate.body} ${var.calc}"

    assert StepRefs.rename(text, "calc", "price") ==
             "${steps.price.body.total} ${steps.price} ${steps.calculate.body} ${var.calc}"

    lua =
      ~s|local a = steps.calc.body\nlocal b = steps["calc"].status\nlocal c = steps.calculate\nlocal d = x.steps.calc|

    # A script's text is its plugin's to rewrite (`Script.rename/4`): the
    # step names it.
    assert StepRefs.rename(script(lua), "calc", "price") ==
             script(
               ~s|local a = steps.price.body\nlocal b = steps["price"].status\nlocal c = steps.calculate\nlocal d = x.steps.calc|
             )

    # A new id that is no Lua name is indexed.
    assert StepRefs.rename(script("return steps.calc.body"), "calc", "the-price") ==
             script(~s|return steps["the-price"].body|)

    # A hyphenated id is only ever indexed.
    assert StepRefs.rename(script(~s|return steps['set-1'].body|), "set-1", "set-2") ==
             script(~s|return steps["set-2"].body|)

    # Settings without their step name no plugin: their text stays.
    assert StepRefs.rename(%{"source" => lua}, "calc", "price") == %{"source" => lua}
  end

  defp script(source), do: %{"plugin" => "script", "settings" => %{"source" => source}}

  test "text that is no script keeps what merely looks like a script's read" do
    settings = %{
      "body" => "See steps.calc and ${steps.calc.body}",
      "headers" => [%{"name" => "x", "value" => "steps['calc']"}]
    }

    assert StepRefs.rename(settings, "calc", "price") == %{
             "body" => "See steps.calc and ${steps.price.body}",
             "headers" => [%{"name" => "x", "value" => "steps['calc']"}]
           }
  end

  test "a step's own id is kept, what it reads is renamed" do
    nodes = [
      %{"id" => "calc", "plugin" => "script", "settings" => %{"source" => "return 1"}},
      %{
        "id" => "after",
        "plugin" => "set",
        "settings" => %{"values" => [%{"from" => %{"in" => "steps", "id" => "calc"}}]}
      }
    ]

    [first, second] = StepRefs.rename(nodes, "calc", "price")
    assert first["id"] == "calc"
    assert second["id"] == "after"
    assert get_in(second, ["settings", "values", Access.at(0), "from", "id"]) == "price"
  end

  test "refers?/2" do
    assert StepRefs.refers?(%{"v" => "${steps.calc.body}"}, "calc")
    refute StepRefs.refers?(%{"v" => "${steps.calculate.body}"}, "calc")
  end
end
