defmodule AlterneraProxyWeb.Live.Shared.TreePathsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.Live.Shared.TreePaths

  describe "subtree?/2" do
    test "a node is its own subtree, so a collapse removes the clicked node too" do
      assert TreePaths.subtree?("0.3", "0.3")
    end

    test "descendants at any depth are inside" do
      assert TreePaths.subtree?("0.3.1", "0.3")
      assert TreePaths.subtree?("0.3.1.t7", "0.3")
      assert TreePaths.subtree?("0.3.1.t7", "0")
    end

    test "ancestors and unrelated branches are outside" do
      refute TreePaths.subtree?("0", "0.3")
      refute TreePaths.subtree?("1.3", "0.3")
      refute TreePaths.subtree?("", "0")
    end

    # The reason this module exists. A bare `String.starts_with?/2` says "0.10"
    # is inside "0.1", so collapsing the second group would also collapse the
    # eleventh — reachable as soon as a tenant has eleven of anything at one
    # level, and the search tree's hashed segments vary in length by design.
    test "a longer sibling index is NOT a descendant" do
      refute TreePaths.subtree?("0.10", "0.1")
      refute TreePaths.subtree?("0.1", "0.10")
      assert TreePaths.subtree?("0.1.0", "0.1")
    end

    test "hashed search-tree segments follow the same rule" do
      refute TreePaths.subtree?("gab12", "gab1")
      assert TreePaths.subtree?("gab1.gcd2", "gab1")
    end
  end

  describe "overlap?/2" do
    test "true in both directions, false for siblings" do
      assert TreePaths.overlap?("0.3", "0.3.1")
      assert TreePaths.overlap?("0.3.1", "0.3")
      assert TreePaths.overlap?("0.3", "0.3")
      refute TreePaths.overlap?("0.3", "0.4")
      refute TreePaths.overlap?("0.1", "0.10")
    end
  end

  describe "parent/1" do
    test "drops the last segment" do
      assert TreePaths.parent("0.3.t12") == "0.3"
      assert TreePaths.parent("0.3") == "0"
      assert TreePaths.parent("gab1.gcd2") == "gab1"
    end

    test "a top-level path has no parent" do
      assert TreePaths.parent("0") == nil
      assert TreePaths.parent("t7") == nil
    end
  end

  describe "any_descendant?/2" do
    test "true only for members strictly below the root" do
      assert TreePaths.any_descendant?(MapSet.new(["0", "0.1"]), "0")
      refute TreePaths.any_descendant?(MapSet.new(["0"]), "0")
      refute TreePaths.any_descendant?(MapSet.new(["0", "1.0"]), "0")
    end

    # The node's own state cannot drive the collapse-vs-expand choice: a
    # children-only collapse leaves it expanded, so it would answer "open"
    # forever and the gesture would never expand again.
    test "a longer sibling index does not count as a descendant" do
      refute TreePaths.any_descendant?(MapSet.new(["0.10"]), "0.1")
    end
  end

  describe "collapse_children/2" do
    test "removes everything below the root but leaves the root itself" do
      set = MapSet.new(["0", "0.1", "0.1.0", "0.10", "0.2"])

      assert TreePaths.collapse_children(set, "0.1") ==
               MapSet.new(["0", "0.1", "0.10", "0.2"])
    end

    test "a root that is not in the set is not added" do
      assert TreePaths.collapse_children(MapSet.new(["0.1.0"]), "0.1") == MapSet.new()
    end

    test "keeps the root itself" do
      set = MapSet.new(["0", "0.1", "0.1.0"])

      assert TreePaths.collapse_children(set, "0") == MapSet.new(["0"])
    end
  end

  describe "missing_chain/1" do
    defp group(path, children, missing? \\ false),
      do: {:group, %{path: path, missing?: missing?, children: children}}

    defp group_map({:group, group}), do: group

    test "walks through levels with no value down to a single leaf" do
      leaf = {:pipeline, :p, "2.0.0.r0"}
      tree = group("2", [group("2.0", [group("2.0.0", [leaf], true)], true)])

      assert TreePaths.missing_chain(group_map(tree)) == {["2.0", "2.0.0"], leaf}
    end

    test "stops at the first level with a real choice in it" do
      tree =
        group("2", [
          group("2.0", [group("2.0.0", [], false), group("2.0.1", [], true)], true)
        ])

      assert TreePaths.missing_chain(group_map(tree)) == {["2.0"], nil}
    end

    test "does not walk into a missing level that has siblings" do
      tree = group("2", [group("2.0", []), group("2.1", [], true)])

      assert TreePaths.missing_chain(group_map(tree)) == {[], nil}
    end

    test "does not walk into a single real value" do
      tree = group("2", [group("2.0", [group("2.0.0", [], true)])])

      assert TreePaths.missing_chain(group_map(tree)) == {[], nil}
    end

    test "a single leaf opens only at the end of a missing chain" do
      leaf = {:test, :t, "2.t0"}

      assert TreePaths.missing_chain(group_map(group("2", [leaf]))) == {[], nil}
      assert TreePaths.missing_chain(group_map(group("2", [leaf], true))) == {[], leaf}
    end

    test "several leaves under the chain stay closed" do
      tree = group("2", [group("2.0", [{:test, :a, "2.0.t0"}, {:test, :b, "2.0.t1"}], true)])

      assert TreePaths.missing_chain(group_map(tree)) == {["2.0"], nil}
    end
  end

  describe "find_group/2" do
    test "finds a nested group by path and ignores leaves" do
      inner = group("0.10", [])
      tree = [group("0", [group("0.1", []), inner, {:pipeline, :p, "0.r0"}])]

      assert {:group, TreePaths.find_group(tree, "0.10")} == inner
      assert TreePaths.find_group(tree, "0.r0") == nil
      assert TreePaths.find_group(tree, "9") == nil
    end
  end
end
