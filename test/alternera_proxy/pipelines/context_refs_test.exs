defmodule AlterneraProxy.Pipelines.ContextRefsTest do
  @moduledoc """
  The context names a pipeline reads and writes (`Pipelines.ContextRefs`,
  spec 063 FR-022, FR-023): reads in templates, locations, conditions and
  Lua, not in Lua comments nor in a write; writes as To rows and targets,
  with the node and path each is at.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.ContextRefs

  defp script(id, source, extra),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => Map.merge(%{"language" => "lua", "source" => source}, extra)
    }

  test "reads: templates, locations, conditions and Lua, not comments or writes" do
    lists = %{
      before: [
        script("lua", ~s|-- context.commented\nreturn context.a .. context["b"]|, %{
          "targets" => [%{"output" => "body", "to" => %{"in" => "context", "name" => "written"}}]
        }),
        %{
          "id" => "tpl",
          "plugin" => "respond",
          "settings" => %{"status" => 200, "body" => "${context.c}/${context.d.x}"}
        }
      ],
      implementation: [
        %{
          "id" => "pick",
          "type" => "choice",
          "branches" => [
            %{
              "id" => "b1",
              "when" => [%{"type" => "context", "name" => "e", "operator" => "exists"}],
              "steps" => []
            }
          ]
        }
      ],
      after: [
        %{
          "id" => "map",
          "plugin" => "rewrite",
          "settings" => %{"from" => %{"in" => "context", "name" => "f"}}
        }
      ]
    }

    assert ContextRefs.reads(lists) == ~w(a b c d e f)
    assert {"tpl", ["c", "d"]} in ContextRefs.node_reads(lists.before, :before)
  end

  test "writes: To rows and targets, each with its node and path" do
    lists = %{
      before: [
        script("one", "return 1", %{
          "targets" => [%{"output" => "body", "to" => %{"in" => "context", "name" => "x"}}]
        }),
        script("two", "return 2", %{"target" => %{"in" => "context", "name" => "y"}})
      ]
    }

    assert ContextRefs.writes(lists) == ~w(x y)

    assert [
             %{name: "x", section: :before, node: "one", path: "before/0"},
             %{name: "y", section: :before, node: "two", path: "before/1"}
           ] = ContextRefs.write_sites(lists)
  end

  test "exclusive?/2: two branches of one choice, never one list" do
    assert ContextRefs.exclusive?("before/0/branch:0/0", "before/0/branch:1/0")
    assert ContextRefs.exclusive?("before/0/branch:0/0", "before/0/otherwise/0")
    refute ContextRefs.exclusive?("before/0", "before/1")
    refute ContextRefs.exclusive?("before/0/branch:0/0", "before/0/branch:0/1")
    refute ContextRefs.exclusive?("before/0/branch:0/0", "before/1/branch:1/0")
  end

  describe "node_use/1" do
    test "a step's own reads and writes, sorted, blank names left out" do
      node =
        script("lua", "return context.b .. context.a", %{
          "targets" => [
            %{"output" => "body", "to" => %{"in" => "context", "name" => "out"}},
            %{"output" => "x", "to" => %{"in" => "context", "name" => " "}}
          ]
        })

      assert ContextRefs.node_use(node) == %{reads: ["a", "b"], writes: ["out"], whole?: false}
    end

    test "a Script using the context table whole names nothing but says so" do
      assert %{reads: [], whole?: true} =
               ContextRefs.node_use(script("lua", "for k in pairs(context) do end", %{}))

      assert %{reads: ["a"], whole?: true} =
               ContextRefs.node_use(script("lua", "local c = context\nreturn context.a", %{}))
    end

    test "only a Script's text is read as Lua" do
      node = %{
        "id" => "t",
        "plugin" => "respond",
        "settings" => %{"source" => "return context"}
      }

      assert ContextRefs.node_use(node) == %{reads: [], writes: [], whole?: false}
    end

    test "a container's own conditions, not the steps inside it" do
      node = %{
        "id" => "pick",
        "type" => "choice",
        "branches" => [
          %{
            "when" => [%{"type" => "context", "name" => "tier", "operator" => "exists"}],
            "steps" => [script("inner", "return context.deep", %{})]
          }
        ]
      }

      assert ContextRefs.node_use(node) == %{reads: ["tier"], writes: [], whole?: false}
    end
  end
end
