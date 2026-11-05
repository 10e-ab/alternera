defmodule AlterneraProxy.Pipelines.RefsRewriteTest do
  @moduledoc """
  `Pipelines.Refs.rename/5` (`Refs.Rewrite`): each form round-trips: what
  the finder found under the old name it finds at the same place under the
  new one, and nothing else changes. A script the plugin cannot rewrite
  safely is left as it is and reported uncertain.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Refs

  defp script(id, source, extra \\ %{}),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => Map.merge(%{"language" => "lua", "source" => source}, extra)
    }

  defp step(id, plugin, settings), do: %{"id" => id, "plugin" => plugin, "settings" => settings}

  defp places(sites, name, scope) do
    for site <- sites,
        site.name == name and site.scope == scope,
        do: {site.form, site.role, site.node, site.path}
  end

  # Renames, then checks the round trip: the places that named `old` name
  # `new`, the other places are as they were.
  defp round_trip(lists, kind, old, new, opts \\ []) do
    scope = opts[:scope]
    before = Refs.sites(lists, kind) ++ declarations(lists, kind)
    assert {:ok, renamed, done} = Refs.rename(lists, kind, old, new, opts)
    later = Refs.sites(renamed, kind) ++ declarations(renamed, kind)

    assert places(later, new, scope) == places(before, old, scope)
    assert places(later, old, scope) == []

    others = fn sites ->
      for site <- sites, {site.name, site.scope} not in [{old, scope}, {new, scope}], do: site
    end

    assert others.(later) == others.(before)
    assert length(done) == length(places(before, old, scope))

    renamed
  end

  defp declarations(lists, kind) when kind in [:input, :inner, :context],
    do: Refs.declarations(lists, kind)

  defp declarations(_lists, _kind), do: []

  test "variables: location, condition, template and Lua" do
    lists = %{
      before: [
        script("lua", ~s|-- vars.a\nreturn vars.a .. vars["a"] .. vars.ab .. "vars.a"|, %{
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "a"}}]
        }),
        step("tpl", "respond", %{"body" => "${var.a} ${var.ab} ${var.a.x}"})
      ],
      after: [
        %{
          "id" => "pick",
          "type" => "choice",
          "branches" => [%{"when" => [%{"type" => "var", "name" => "a"}], "steps" => []}]
        }
      ]
    }

    # The string literal `"vars.a"` is no read to the variables' finder
    # either: it reads outside comments, and so the script is uncertain.
    assert {:partial, renamed, _done, left} = Refs.rename(lists, :var, "a", "z")
    assert [_ | _] = left
    assert Enum.all?(left, &(&1.form == :lua and match?({:uncertain, _reason}, &1.certainty)))
    assert get_in(renamed, [:before, Access.at(0), "settings", "source"]) =~ "vars.a .."

    assert get_in(renamed, [:before, Access.at(1), "settings", "body"]) ==
             "${var.z} ${var.ab} ${var.z.x}"

    plain =
      put_in(
        lists,
        [:before, Access.at(0), "settings", "source"],
        ~s|-- vars.a\nreturn vars.a .. vars['a'] .. vars.ab|
      )

    renamed = round_trip(plain, :var, "a", "z")

    assert get_in(renamed, [:before, Access.at(0), "settings", "source"]) ==
             ~s|-- vars.a\nreturn vars.z .. vars["z"] .. vars.ab|

    assert get_in(renamed, [:before, Access.at(0), "settings", "targets", Access.at(0), "to"]) ==
             %{"in" => "vars", "name" => "z"}
  end

  test "steps: location, condition, template and Lua; the step's own id stays" do
    lists = %{
      before: [
        script("calc", "return 1"),
        script(
          "lua",
          ~s|-- steps.calc\nreturn steps.calc.body .. steps["calc"].status .. "steps.calc"|
        ),
        step("set", "set", %{
          "values" => [%{"from" => %{"in" => "steps", "id" => "calc", "output" => "status"}}],
          "body" => "${steps.calc.headers.etag} ${steps.calc} ${steps.calculate.body}"
        })
      ],
      after: [
        %{
          "id" => "pick",
          "type" => "choice",
          "branches" => [
            %{
              "when" => [%{"type" => "step", "id" => "calc", "output" => "status"}],
              "steps" => []
            }
          ]
        }
      ]
    }

    renamed = round_trip(lists, :step, "calc", "price")

    assert get_in(renamed, [:before, Access.at(0), "id"]) == "calc"

    assert get_in(renamed, [:before, Access.at(1), "settings", "source"]) ==
             ~s|-- steps.calc\nreturn steps.price.body .. steps["price"].status .. "steps.calc"|

    assert get_in(renamed, [:before, Access.at(2), "settings", "body"]) ==
             "${steps.price.headers.etag} ${steps.price} ${steps.calculate.body}"
  end

  test "a key of a step output: location, condition and template, scoped by step and output" do
    lists = %{
      before: [
        step("set", "set", %{
          "values" => [
            %{
              "from" => %{
                "in" => "steps",
                "id" => "calc",
                "output" => "outputs",
                "key" => "total"
              }
            },
            %{
              "from" => %{
                "in" => "steps",
                "id" => "other",
                "output" => "outputs",
                "key" => "total"
              }
            },
            %{"from" => %{"in" => "steps", "id" => "calc", "output" => "body", "path" => "total"}}
          ],
          "body" =>
            "${steps.calc.outputs.total} ${steps.calc.outputs.totals} ${steps.calc.body.total}"
        })
      ],
      after: [
        %{
          "id" => "pick",
          "type" => "choice",
          "branches" => [
            %{
              "when" => [
                %{
                  "type" => "step",
                  "id" => "calc",
                  "output" => "outputs",
                  "key" => "total",
                  "value" => "1"
                }
              ],
              "steps" => []
            }
          ]
        }
      ]
    }

    renamed = round_trip(lists, :step_output, "total", "sum", scope: {"calc", "outputs"})
    values = get_in(renamed, [:before, Access.at(0), "settings", "values"])

    assert Enum.map(values, & &1["from"]["key"]) == ["sum", "total", nil]

    assert get_in(renamed, [:before, Access.at(0), "settings", "body"]) ==
             "${steps.calc.outputs.sum} ${steps.calc.outputs.totals} ${steps.calc.body.total}"

    assert get_in(renamed, [
             :after,
             Access.at(0),
             "branches",
             Access.at(0),
             "when",
             Access.at(0),
             "key"
           ]) ==
             "sum"
  end

  test "a key of a step output: the step that gives it and the scripts that read it" do
    lists = %{
      before: [
        script("calc", "outputs.total = 1\noutputs.n = outputs.total\nreturn nil", %{
          "outputs" => [%{"name" => "total"}, %{"name" => "n"}],
          "targets" => [
            %{"output" => "outputs", "key" => "total", "to" => %{"in" => "vars", "name" => "t"}},
            %{"output" => "outputs", "key" => "n", "to" => %{"in" => "vars", "name" => "n"}}
          ]
        }),
        script("reader", ~s|return steps.calc.outputs.total .. steps["calc"].outputs["total"]|),
        script("whole", "local o = steps.calc.outputs\nreturn o.total")
      ]
    }

    assert {:partial, renamed, _done, [left]} =
             Refs.rename(lists, :step_output, "total", "sum", scope: {"calc", "outputs"})

    calc = get_in(renamed, [:before, Access.at(0), "settings"])
    assert calc["source"] == "outputs.sum = 1\noutputs.n = outputs.sum\nreturn nil"
    assert Enum.map(calc["outputs"], & &1["name"]) == ["sum", "n"]
    assert Enum.map(calc["targets"], & &1["key"]) == ["sum", "n"]

    assert get_in(renamed, [:before, Access.at(1), "settings", "source"]) ==
             ~s|return steps.calc.outputs.sum .. steps["calc"].outputs["sum"]|

    # A script that takes the output whole is left, and says so.
    assert left.path == [:before, 2, "settings"]
    assert {:uncertain, _reason} = left.certainty

    assert get_in(renamed, [:before, Access.at(2), "settings", "source"]) ==
             "local o = steps.calc.outputs\nreturn o.total"
  end

  test "context: reads, writes, Lua and the declaration" do
    lists = %{
      context: [%{"name" => "tier", "type" => "text"}],
      before: [
        script("lua", ~s|return context.tier .. context["tier"]|, %{
          "targets" => [%{"output" => "body", "to" => %{"in" => "context", "name" => "tier"}}]
        }),
        step("tpl", "respond", %{"body" => "${context.tier}"})
      ]
    }

    renamed = round_trip(lists, :context, "tier", "plan")
    assert renamed.context == [%{"name" => "plan", "type" => "text"}]

    assert get_in(renamed, [:before, Access.at(0), "settings", "source"]) ==
             ~s|return context.plan .. context["plan"]|
  end

  test "inputs and inner parameters, with their declarations" do
    lists = %{
      parameters: [
        %{"name" => "id", "kind" => "input"},
        %{"name" => "timing", "kind" => "inner"}
      ],
      before: [
        script("lua", ~s|return input.id|),
        step("tpl", "respond", %{"body" => "${input.id}"}),
        step("set", "set", %{
          "values" => [
            %{
              "from" => %{"in" => "input", "name" => "id"},
              "to" => %{"in" => "outer", "name" => "timing"}
            }
          ]
        })
      ]
    }

    renamed = round_trip(lists, :input, "id", "item_id")
    assert hd(renamed.parameters)["name"] == "item_id"

    renamed = round_trip(renamed, :inner, "timing", "duration")
    assert List.last(renamed.parameters)["name"] == "duration"
  end

  test "stores: a Store step and a script's literal names" do
    lists = %{
      before: [
        step("get", "store", %{"store" => "carts", "operation" => "get", "key" => "k"}),
        script("lua", ~s|store.put("carts", "k", 1)\nreturn store.get('carts', "k")|)
      ]
    }

    renamed = round_trip(lists, :store, "carts", "baskets")

    assert get_in(renamed, [:before, Access.at(1), "settings", "source"]) ==
             ~s|store.put("baskets", "k", 1)\nreturn store.get('baskets', "k")|
  end

  test "a script with its own local steps is left as it is, uncertain" do
    source = ~s|local x = steps.calc.body\nlocal steps = {calc = 1}\nreturn steps.calc|

    lists = %{
      before: [
        script("lua", source),
        step("set", "set", %{"values" => [%{"from" => %{"in" => "steps", "id" => "calc"}}]})
      ]
    }

    assert {:partial, renamed, [done], [left]} = Refs.rename(lists, :step, "calc", "price")
    assert done.form == :location
    assert left.form == :lua
    assert left.certainty == {:uncertain, "the script text could not be rewritten safely"}
    assert get_in(renamed, [:before, Access.at(0), "settings", "source"]) == source
  end

  test "a script reaching steps by a computed name is reported, not rewritten" do
    lists = %{before: [script("lua", "local k = 'calc'\nreturn steps[k].body")]}

    assert {:partial, ^lists, [], [%{name: nil, certainty: {:uncertain, _}}]} =
             Refs.rename(lists, :step, "calc", "price")
  end

  test "renaming to the same name changes nothing" do
    lists = %{before: [step("tpl", "respond", %{"body" => "${var.a}"})]}
    assert {:ok, ^lists, []} = Refs.rename(lists, :var, "a", "a")
  end
end
