defmodule AlterneraProxy.Pipelines.RefsTest do
  @moduledoc """
  `Pipelines.Refs.sites/2`: every place a pipeline names something, with
  its section, node and path, built by the finders; `names/1` of the sites
  is what the finder's own function answers.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.ContextRefs
  alias AlterneraProxy.Pipelines.Nesting
  alias AlterneraProxy.Pipelines.Refs
  alias AlterneraProxy.Pipelines.StoreRefs
  alias AlterneraProxy.Pipelines.VarRefs
  alias AlterneraProxy.Plugin.StepOutputs

  defp script(id, source, extra \\ %{}),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => Map.merge(%{"language" => "lua", "source" => source}, extra)
    }

  defp step(id, plugin, settings), do: %{"id" => id, "plugin" => plugin, "settings" => settings}

  # The sites as comparable tuples, sorted.
  defp summary(sites) do
    sites
    |> Enum.map(&{&1.name, &1.form, &1.role, &1.section, &1.node, &1.path})
    |> Enum.sort()
  end

  defp read_names(sites), do: sites |> Enum.filter(&(&1.role == :read)) |> Refs.names()
  defp write_names(sites), do: sites |> Enum.filter(&(&1.role == :write)) |> Refs.names()

  describe ":var" do
    setup do
      lists = %{
        before: [
          script("lua", ~s|-- vars.commented\nreturn vars.a .. vars["b"]|, %{
            "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
          }),
          step("tpl", "respond", %{"body" => "${var.c}"})
        ],
        implementation: [
          %{
            "id" => "pick",
            "type" => "choice",
            "branches" => [
              %{
                "when" => [%{"type" => "var", "name" => "d", "operator" => "exists"}],
                "steps" => [
                  step("set", "set", %{
                    "values" => [
                      %{
                        "from" => %{"in" => "vars", "name" => "e"},
                        "to" => %{"in" => "vars", "name" => "f"}
                      }
                    ]
                  })
                ]
              }
            ]
          }
        ]
      }

      %{lists: lists}
    end

    test "every read and write with its place", %{lists: lists} do
      set = [:implementation, 0, "branches", 0, "steps", 0, "settings", "values", 0]

      assert summary(Refs.sites(lists, :var)) ==
               Enum.sort([
                 {"a", :lua, :read, :before, "lua", [:before, 0, "settings"]},
                 {"b", :lua, :read, :before, "lua", [:before, 0, "settings"]},
                 {"out", :location, :write, :before, "lua",
                  [:before, 0, "settings", "targets", 0, "to"]},
                 {"c", :template, :read, :before, "tpl", [:before, 1, "settings", "body"]},
                 {"d", :condition, :read, :implementation, "pick",
                  [:implementation, 0, "branches", 0, "when", 0]},
                 {"e", :location, :read, :implementation, "set", set ++ ["from"]},
                 {"f", :location, :write, :implementation, "set", set ++ ["to"]}
               ])
    end

    test "names are the finder's", %{lists: lists} do
      sites = Refs.sites(lists, :var)
      assert read_names(sites) == VarRefs.reads(lists)
      assert write_names(sites) == VarRefs.writes(lists)
    end
  end

  describe ":step and :step_output" do
    setup do
      lists = %{
        before: [
          script("calc", "return 1"),
          script("lua", ~s|return steps.calc.body .. steps["other"].status|),
          step("set", "set", %{
            "values" => [%{"from" => %{"in" => "steps", "id" => "calc", "output" => "status"}}],
            "body" => "${steps.calc.headers.etag} ${steps.calc}"
          })
        ],
        after: [
          %{
            "id" => "pick",
            "type" => "choice",
            "branches" => [
              %{
                "when" => [
                  %{"type" => "step", "id" => "calc", "output" => "status", "value" => "200"}
                ],
                "steps" => []
              }
            ]
          }
        ]
      }

      %{lists: lists}
    end

    test "every place a step is named, its own id not among them", %{lists: lists} do
      assert summary(Refs.sites(lists, :step)) ==
               Enum.sort([
                 {"calc", :lua, :read, :before, "lua", [:before, 1, "settings"]},
                 {"other", :lua, :read, :before, "lua", [:before, 1, "settings"]},
                 {"calc", :location, :read, :before, "set",
                  [:before, 2, "settings", "values", 0, "from"]},
                 {"calc", :template, :read, :before, "set", [:before, 2, "settings", "body"]},
                 {"calc", :template, :read, :before, "set", [:before, 2, "settings", "body"]},
                 {"calc", :condition, :read, :after, "pick",
                  [:after, 0, "branches", 0, "when", 0]}
               ])
    end

    test "a key of a step output carries its step and output as scope", %{lists: lists} do
      outputs =
        lists
        |> Refs.sites(:step_output)
        |> Enum.map(&{&1.scope, &1.name, &1.form, &1.certainty})
        |> Enum.sort()

      # Only the template names a key (`etag` of `headers`); a script names
      # the output it reads, its keys left to its plugin.
      assert outputs ==
               Enum.sort([
                 {{"calc", "headers"}, "etag", :template, :certain},
                 {{"calc", "body"}, nil, :lua, :certain},
                 {{"other", "status"}, nil, :lua, :certain}
               ])

      structural =
        for site <- StepOutputs.sites(lists), site.output != nil, do: {site.id, site.output}

      assert Enum.sort(structural) == Enum.sort(StepOutputs.settings_refs(lists))
    end

    test "a script reaching steps by a computed name is one uncertain place" do
      lists = %{before: [script("lua", "local k = 'calc'\nreturn steps[k].body")]}

      assert [%{name: nil, form: :lua, certainty: {:uncertain, _reason}}] =
               Refs.sites(lists, :step)
    end
  end

  describe ":context" do
    test "reads, writes and a script reading the whole table" do
      lists = %{
        before: [
          script("lua", ~s|return context.a|, %{
            "targets" => [%{"output" => "body", "to" => %{"in" => "context", "name" => "w"}}]
          }),
          step("tpl", "respond", %{"body" => "${context.b}"}),
          script("whole", "for k in pairs(context) do end")
        ],
        implementation: [
          %{
            "id" => "kept",
            "type" => "around",
            "plugin" => "response_cache",
            "settings" => %{"key" => "${context.c}"},
            "steps" => [step("map", "rewrite", %{"from" => %{"in" => "context", "name" => "d"}})]
          }
        ]
      }

      sites = Refs.sites(lists, :context)

      assert summary(sites) ==
               Enum.sort([
                 {"a", :lua, :read, :before, "lua", [:before, 0, "settings"]},
                 {"w", :location, :write, :before, "lua",
                  [:before, 0, "settings", "targets", 0, "to"]},
                 {"b", :template, :read, :before, "tpl", [:before, 1, "settings", "body"]},
                 {nil, :lua, :read, :before, "whole", [:before, 2, "settings"]},
                 {"c", :template, :read, :implementation, "kept",
                  [:implementation, 0, "settings", "key"]},
                 {"d", :location, :read, :implementation, "map",
                  [:implementation, 0, "steps", 0, "settings", "from"]}
               ])

      assert [%{certainty: {:uncertain, "the script reads the whole context"}}] =
               Enum.filter(sites, &is_nil(&1.name))

      assert read_names(sites) == ContextRefs.reads(lists)
      assert write_names(sites) == ContextRefs.writes(lists)
    end
  end

  describe ":input and :inner" do
    test "the inputs a pipeline reads, not those of an inline loop" do
      lists = %{
        before: [
          script("lua", ~s|return input.a .. input["b"]|),
          step("tpl", "respond", %{"body" => "${input.c}"}),
          %{
            "id" => "loop",
            "type" => "for_each",
            "settings" => %{"each" => "${input.d}"},
            "steps" => [step("inner", "respond", %{"body" => "${input.item}"})]
          }
        ],
        after: [
          %{
            "id" => "pick",
            "type" => "choice",
            "branches" => [
              %{"when" => [%{"type" => "input", "name" => "e"}], "steps" => []}
            ]
          }
        ]
      }

      sites = Refs.sites(lists, :input)

      assert summary(sites) ==
               Enum.sort([
                 {"a", :lua, :read, :before, "lua", [:before, 0, "settings"]},
                 {"b", :lua, :read, :before, "lua", [:before, 0, "settings"]},
                 {"c", :template, :read, :before, "tpl", [:before, 1, "settings", "body"]},
                 {"d", :template, :read, :before, "loop", [:before, 2, "settings", "each"]},
                 {"e", :condition, :read, :after, "pick", [:after, 0, "branches", 0, "when", 0]}
               ])

      assert Refs.names(sites) == CallInputs.refs(lists)
    end

    test "the inner parameters a pipeline writes for its wrappers" do
      lists = %{
        implementation: [
          step("set", "set", %{
            "values" => [%{"value" => "1", "to" => %{"in" => "outer", "name" => "health"}}]
          })
        ]
      }

      assert summary(Refs.sites(lists, :inner)) == [
               {"health", :location, :write, :implementation, "set",
                [:implementation, 0, "settings", "values", 0, "to"]}
             ]

      assert Refs.names(Refs.sites(lists, :inner)) ==
               Nesting.outer_fills(%{implementation: lists.implementation})
    end
  end

  describe ":store" do
    test "a Store step's store and a script's literal names" do
      lists = %{
        before: [
          step("get", "store", %{"store" => "carts", "operation" => "get", "key" => "k"}),
          script("lua", ~s|store.put("orders", "k", 1)\nreturn store.get('carts', "k")|)
        ]
      }

      sites = Refs.sites(lists, :store)

      assert summary(sites) ==
               Enum.sort([
                 {"carts", :location, :read, :before, "get", [:before, 0, "settings"]},
                 {"carts", :lua, :read, :before, "lua", [:before, 1, "settings"]},
                 {"orders", :lua, :write, :before, "lua", [:before, 1, "settings"]}
               ])

      {reads, writes} = StoreRefs.refs(lists)
      assert read_names(sites) == Enum.sort(reads)
      assert write_names(sites) == Enum.sort(writes)
    end
  end

  describe "declarations" do
    test "parameters by kind and context entries" do
      pipeline = %{
        parameters: [
          %{"name" => "id", "kind" => "input", "type" => "text"},
          %{"name" => "timing", "kind" => "inner", "type" => "number"}
        ],
        context: [%{"name" => "request_id", "type" => "text"}]
      }

      assert [%{name: "id", form: :declaration, role: :declare, path: [:parameters, 0]}] =
               Refs.declarations(pipeline, :input)

      assert [%{name: "timing", path: [:parameters, 1]}] = Refs.declarations(pipeline, :inner)

      assert [%{name: "request_id", kind: :context, path: [:context, 0]}] =
               Refs.declarations(pipeline, :context)
    end
  end
end
