defmodule ReactiveProxy.Pipelines.NodeTest do
  @moduledoc """
  The step tree: node types, walk order and paths, and a disabled
  container's contents.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.Node

  defp step(id), do: %{"id" => id, "plugin" => "rewrite", "settings" => %{}}

  @tree [
    %{"id" => "rewrite-1", "plugin" => "rewrite", "settings" => %{}},
    %{"id" => "rewrite-2", "plugin" => "rewrite", "settings" => %{}},
    %{
      "id" => "choice-1",
      "type" => "choice",
      "branches" => [
        %{
          "when" => [%{"type" => "method", "value" => "GET"}],
          "steps" => [
            %{"id" => "a", "plugin" => "rewrite", "settings" => %{}},
            %{"id" => "b", "plugin" => "rewrite", "settings" => %{}}
          ]
        },
        %{
          "when" => [%{"type" => "method", "value" => "POST"}],
          "steps" => [%{"id" => "c", "plugin" => "rewrite", "settings" => %{}}]
        }
      ],
      "otherwise" => [%{"id" => "d", "plugin" => "rewrite", "settings" => %{}}]
    },
    %{
      "id" => "try-1",
      "type" => "try",
      "steps" => [%{"id" => "e", "plugin" => "script", "settings" => %{}}],
      "catches" => [
        %{
          "errors" => ["timeout"],
          "steps" => [%{"id" => "f", "plugin" => "rewrite", "settings" => %{}}],
          "then" => "continue"
        }
      ]
    }
  ]

  describe "type/1" do
    test "tells steps from containers, stored or prepared" do
      assert Node.type(step("x")) == :step
      assert Node.type(%{"type" => "choice"}) == :choice
      assert Node.type(%{type: :try}) == :try
      refute Node.container?(step("x"))
      assert Node.container?(%{"type" => "try"})
    end
  end

  describe "flatten/3" do
    test "walks depth first, a container before its contents, with paths" do
      assert Enum.map(Node.flatten(@tree, "on_request"), fn {node, path} ->
               {Node.id(node), path}
             end) == [
               {"rewrite-1", "on_request/0"},
               {"rewrite-2", "on_request/1"},
               {"choice-1", "on_request/2"},
               {"a", "on_request/2/branch:0/0"},
               {"b", "on_request/2/branch:0/1"},
               {"c", "on_request/2/branch:1/0"},
               {"d", "on_request/2/otherwise/0"},
               {"try-1", "on_request/3"},
               {"e", "on_request/3/try/0"},
               {"f", "on_request/3/catch:0/0"}
             ]
    end

    test "a disabled container's contents are skipped when asked" do
      tree = [
        %{
          "id" => "c1",
          "type" => "choice",
          "enabled" => false,
          "branches" => [%{"when" => [], "steps" => [step("x")]}]
        }
      ]

      assert tree |> Node.flatten("on_response") |> Enum.map(&Node.id(elem(&1, 0))) == ["c1", "x"]

      assert tree
             |> Node.flatten("on_response", skip_disabled: true)
             |> Enum.map(&Node.id(elem(&1, 0))) == ["c1"]
    end

    test "reads prepared (atom-keyed) nodes" do
      prepared = [
        %{
          id: "t",
          type: :try,
          steps: [%{id: "s", plugin: "rewrite"}],
          catches: [%{steps: [%{id: "k", plugin: "rewrite"}]}]
        }
      ]

      assert prepared |> Node.flatten("on_request") |> Enum.map(&elem(&1, 1)) ==
               ["on_request/0", "on_request/0/try/0", "on_request/0/catch:0/0"]
    end
  end

  test "path/2 joins a section and segments" do
    assert Node.path("on_request", [2, "branch:0", 1]) == "on_request/2/branch:0/1"
  end

  test "ids/1 lists every id at every depth" do
    assert Node.ids(@tree) == ~w(rewrite-1 rewrite-2 choice-1 a b c d try-1 e f)
  end

  test "steps_in/1 lists the plugin steps only" do
    assert @tree |> Node.steps_in() |> Enum.map(&Node.id/1) == ~w(rewrite-1 rewrite-2 a b c d e f)
  end

  test "map_tree/3 rebuilds every node with its path" do
    tagged = Node.map_tree(@tree, "on_request", fn node, path -> Map.put(node, "path", path) end)

    assert tagged
           |> Node.flatten("on_request")
           |> Enum.all?(fn {node, path} -> node["path"] == path end)
  end

  test "disabled?/1 reads stored and prepared nodes" do
    assert Node.disabled?(%{"enabled" => false})
    assert Node.disabled?(%{disabled: true})
    refute Node.disabled?(step("x"))
  end
end
