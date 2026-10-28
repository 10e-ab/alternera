defmodule AlterneraProxy.Pipelines.TreeIdsTest do
  @moduledoc """
  `Step.assign_ids/2` and `Step.assign_flow_ids/2` give ids tree-wide:
  every node of the sections and On error, containers included (`choice-<n>`,
  `try-<n>`), unique across the pipeline; a stored identical step keeps
  its id wherever it moved.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Step

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"A" => "1"}}]}
  }
  @other %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"B" => "2"}}]}
  }

  defp ids(nodes), do: Node.ids(nodes)

  test "containers get choice-<n> and try-<n>, steps inside them their plugin's" do
    tree = [
      %{
        "type" => "choice",
        "branches" => [%{"when" => [], "steps" => [@header]}],
        "otherwise" => [@other]
      },
      %{
        "type" => "try",
        "steps" => [@header],
        "catches" => [%{"steps" => [], "then" => "continue"}]
      },
      %{"type" => "choice", "branches" => [%{"when" => [], "steps" => []}]}
    ]

    assert ids(Step.assign_ids(tree)) == ~w(choice-1 rewrite-1 rewrite-2 try-1 rewrite-3 choice-2)
  end

  test "ids are unique across the sections and On error" do
    lists = %{"before" => [@header], "after" => [@header], "on_error" => [@other]}
    assigned = Step.assign_flow_ids(lists)

    assert ids(assigned["before"]) == ["rewrite-1"]
    assert ids(assigned["after"]) == ["rewrite-2"]
    assert ids(assigned["on_error"]) == ["rewrite-3"]
  end

  test "a given id is kept and a default avoids it at any depth" do
    tree = [
      %{
        "type" => "try",
        "id" => "guard",
        "steps" => [Map.put(@header, "id", "rewrite-1"), @other],
        "catches" => []
      }
    ]

    assert ids(Step.assign_ids(tree)) == ~w(guard rewrite-1 rewrite-2)
  end

  test "a stored step keeps its id when it moves into a container or another list" do
    previous = %{"on_error" => [Map.put(@header, "id", "tagger")]}

    lists = %{
      "after" => [
        %{"type" => "choice", "branches" => [%{"when" => [], "steps" => [@header]}]}
      ],
      "on_error" => []
    }

    assigned = Step.assign_flow_ids(lists, previous)
    assert ids(assigned["after"]) == ["choice-1", "tagger"]
  end

  test "only the list keys given come back" do
    assert Map.keys(Step.assign_flow_ids(%{"implementation" => [@header]})) == ["implementation"]
  end

  test "normalize/1 keeps on_error continue and timeout_ms, drops fail" do
    {:ok, step} =
      Step.normalize(Map.merge(@header, %{"on_error" => "continue", "timeout_ms" => 500}))

    assert step["on_error"] == "continue"
    assert step["timeout_ms"] == 500

    {:ok, step} = Step.normalize(Map.put(@header, "on_error", "fail"))
    refute Map.has_key?(step, "on_error")
  end

  test "definition/1 ignores the policy and the timeout" do
    assert Step.definition(Map.merge(@header, %{"on_error" => "continue", "timeout_ms" => 5})) ==
             @header
  end
end
