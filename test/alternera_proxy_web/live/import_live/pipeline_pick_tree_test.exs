defmodule AlterneraProxyWeb.ImportLive.PipelinePickTreeTest do
  @moduledoc """
  The import's pipelines as a tree: grouped as the Pipelines tree is by
  default, a whole group ticked at once, groups opened and closed.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.Components.PickTree
  alias AlterneraProxyWeb.ImportLive.PipelinePick

  defp entry(id, name, host, labels \\ %{}, status \\ :added) do
    %{
      id: id,
      name: name,
      status: status,
      from: nil,
      to: %{host_pattern: host, labels: labels}
    }
  end

  defp state(entries, group_by \\ []) do
    %{
      kind: :pipelines,
      result: %{pipelines: entries},
      keys: MapSet.new(entries, & &1.id),
      left_out: MapSet.new(),
      view: :tree,
      group_by: group_by,
      groups_flipped: MapSet.new()
    }
  end

  defp groups(nodes), do: for({:group, group} <- nodes, do: {group.value, group.path})

  test "without a tenant default the pipelines group by host, the host label first" do
    tree =
      PipelinePick.tree(
        state([
          entry("a", "A", "b.example.com"),
          entry("b", "B", "*", %{"host" => "a.example.com"}),
          entry("c", "C", "b.example.com")
        ])
      )

    assert groups(tree) == [
             {"a.example.com", "host=a.example.com"},
             {"b.example.com", "host=b.example.com"}
           ]

    assert [{:group, %{items: [%{id: "a"}, %{id: "c"}], open?: false}}] = tl(tree)
  end

  test "the tenant's keys some pipeline carries come first, the rest under (no key)" do
    tree =
      PipelinePick.tree(
        state(
          [
            entry("a", "A", "h", %{"api" => "erp"}),
            entry("b", "B", "h")
          ],
          ["missing", "api"]
        )
      )

    assert groups(tree) == [{"erp", "api=erp"}, {"(no api)", "api="}]
  end

  test "a group that is the only one at its level starts open" do
    assert [{:group, %{open?: true}}] =
             PipelinePick.tree(state([entry("a", "A", "h"), entry("b", "B", "h")]))
  end

  test "unticking an imported group leaves its pipelines out, ticking it imports them all" do
    state = state([entry("a", "A", "x"), entry("b", "B", "y"), entry("c", "C", "y")])

    {:ok, state} = PipelinePick.handle("pick_group", %{"path" => "host=y"}, state)
    assert state.left_out == MapSet.new(["b", "c"])

    {:ok, state} = PipelinePick.handle("pick_group", %{"path" => "host=y"}, state)
    assert state.left_out == MapSet.new()

    # Partly imported: the tick imports the rest.
    {:ok, state} = PipelinePick.handle("pick", %{"id" => "b"}, state)
    {:ok, state} = PipelinePick.handle("pick_group", %{"path" => "host=y"}, state)
    assert state.left_out == MapSet.new()
  end

  test "a group leaves out only the pipelines the import writes" do
    state = %{state([entry("a", "A", "x"), entry("b", "B", "x")]) | keys: MapSet.new(["a"])}

    {:ok, state} = PipelinePick.handle("pick_group", %{"path" => "host=x"}, state)
    assert state.left_out == MapSet.new(["a"])
  end

  test "Expand all and Collapse all set every group" do
    state = state([entry("a", "A", "x"), entry("b", "B", "y")])

    {:ok, opened} = PipelinePick.handle("pick_groups_open", %{"open" => "true"}, state)
    assert opened.groups_flipped == MapSet.new(["host=x", "host=y"])

    {:ok, closed} = PipelinePick.handle("pick_groups_open", %{"open" => "false"}, opened)
    assert closed.groups_flipped == MapSet.new()

    {:ok, toggled} = PipelinePick.handle("pick_group_toggle", %{"path" => "host=y"}, closed)
    assert toggled.groups_flipped == MapSet.new(["host=y"])
  end

  test "a group keeps its path, and so its open state, when the groups around it change" do
    state = state([entry("a", "A", "x"), entry("b", "B", "y"), entry("c", "C", "z")])
    {:ok, toggled} = PipelinePick.handle("pick_group_toggle", %{"path" => "host=y"}, state)

    fewer = %{toggled | result: %{pipelines: [entry("b", "B", "y"), entry("c", "C", "z")]}}
    [{:group, y}, {:group, z}] = PipelinePick.tree(fewer)

    assert {y.path, z.path} == {"host=y", "host=z"}
    assert PickTree.open?(y, fewer.groups_flipped)
    refute PickTree.open?(z, fewer.groups_flipped)
  end

  test "the view switches between tree and list" do
    {:ok, state} = PipelinePick.handle("pick_view", %{"view" => "list"}, state([]))
    assert state.view == :list
    assert :error == PipelinePick.handle("pick_view", %{"view" => "other"}, state)
  end
end
