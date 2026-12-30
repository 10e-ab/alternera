defmodule AlterneraWeb.Components.AlterneraExpandableTreeTest do
  use ExUnit.Case, async: true

  alias AlterneraWeb.Components.AlterneraExpandableTree, as: Tree

  defp leaves(range, parent), do: for(i <- range, do: {:test, %{n: i}, "#{parent}t#{i}"})

  defp group(path, children),
    do:
      {:group, %{path: path, key: "k", value: path, count: length(children), children: children}}

  defp entries(nodes, expanded, shown \\ %{}),
    do:
      Tree.entries(
        nodes,
        MapSet.new(expanded),
        %{},
        fn _ -> %{} end,
        fn _, _ -> %{} end,
        shown
      )

  describe "a long level" do
    test "shows its first 50 leaves and how many there are" do
      [%{children: children}] = entries([group("0", leaves(1..120, "0."))], ["0"])

      assert length(children) == 51
      assert %{kind: :more, parent: "0", shown: 50, total: 120, next: 50} = List.last(children)
    end

    test "shows 50 more each time, and no button at the end" do
      nodes = [group("0", leaves(1..120, "0."))]
      shown = Tree.show_more(%{}, nodes, MapSet.new(["0"]), "0")
      [%{children: children}] = entries(nodes, ["0"], shown)
      assert %{kind: :more, shown: 100, next: 20} = List.last(children)

      [%{children: children}] =
        entries(nodes, ["0"], Tree.show_more(shown, nodes, MapSet.new(["0"]), "0"))

      assert length(children) == 120
      refute Enum.any?(children, &(&1.kind == :more))
    end

    test "always holds an expanded leaf" do
      [%{children: children}] =
        entries([group("0", leaves(1..120, "0."))], ["0", "0.t80"])

      assert Enum.any?(children, &(&1.path == "0.t80"))
      assert %{shown: 80} = List.last(children)
    end

    test "Show more adds to what an expanded leaf made the level show" do
      nodes = [group("0", leaves(1..300, "0."))]
      expanded = ["0", "0.t180"]
      shown = Tree.show_more(%{}, nodes, MapSet.new(expanded), "0")

      [%{children: children}] = entries(nodes, expanded, shown)
      assert %{kind: :more, shown: 230} = List.last(children)
    end

    test "a closed leaf keeps its place, in a group and without one" do
      open = MapSet.new(["0", "0.t180"])
      now = MapSet.new(["0"])
      nodes = [group("0", leaves(1..300, "0."))]
      shown = Tree.keep_shown(%{}, nodes, open, now)

      [%{children: children}] = entries(nodes, now, shown)
      assert %{kind: :more, shown: 180} = List.last(children)

      flat = leaves(1..300, "")
      shown = Tree.keep_shown(%{}, flat, MapSet.new(["t180"]), MapSet.new())
      assert %{kind: :more, shown: 180} = List.last(entries(flat, [], shown))
    end

    test "a group that is gone changes nothing" do
      assert Tree.show_more(%{}, [], MapSet.new(), "4") == %{}
      assert Tree.keep_shown(%{}, [], MapSet.new(["4", "4.t1"]), MapSet.new()) == %{}
    end

    test "groups are never cut" do
      nodes = for i <- 0..79, do: group("#{i}", leaves(1..1, "#{i}."))
      assert length(entries(nodes, [])) == 80
    end
  end

  test "prune keeps paths, drops empty groups and counts what is left" do
    tree = [
      group("0", [group("0.0", leaves(1..3, "0.0.")), group("0.1", leaves(4..5, "0.1."))]),
      group("1", leaves(6..7, "1."))
    ]

    assert [{:group, %{path: "0", count: 1, children: [{:group, inner}]}}] =
             narrowed = Tree.prune(tree, &(&1.n == 5))

    assert %{path: "0.1", count: 1, children: [{:test, %{n: 5}, "0.1.t5"}]} = inner
    assert Tree.group_paths(narrowed) == ["0", "0.1"]
  end
end
