defmodule ReactiveProxyWeb.Live.Shared.TreePathsTest do
  use ExUnit.Case, async: true

  alias ReactiveProxyWeb.Live.Shared.TreePaths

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

  describe "descendants/2" do
    test "returns the root plus everything under it, and nothing else" do
      set = MapSet.new(["0", "0.1", "0.1.0", "0.10", "0.1.0.t3", "1", "1.0"])

      assert TreePaths.descendants(set, "0.1") ==
               MapSet.new(["0.1", "0.1.0", "0.1.0.t3"])
    end

    test "a root that is not in the set still yields its present descendants" do
      set = MapSet.new(["0.1.0", "0.1.1"])
      assert TreePaths.descendants(set, "0.1") == MapSet.new(["0.1.0", "0.1.1"])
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

    test "differs from collapse_subtree/2 only by the root" do
      set = MapSet.new(["0", "0.1", "0.1.0"])

      assert TreePaths.collapse_children(set, "0") == MapSet.new(["0"])
      assert TreePaths.collapse_subtree(set, "0") == MapSet.new()
    end
  end

  describe "collapse_subtree/2" do
    test "removes the root and its descendants, keeping ancestors and siblings" do
      set = MapSet.new(["0", "0.1", "0.1.0", "0.10", "0.2", "1"])

      assert TreePaths.collapse_subtree(set, "0.1") ==
               MapSet.new(["0", "0.10", "0.2", "1"])
    end

    test "collapsing the root of the tree empties everything beneath it" do
      set = MapSet.new(["0", "0.1", "0.1.0"])
      assert TreePaths.collapse_subtree(set, "0") == MapSet.new()
    end

    test "a path with nothing under it is a plain delete" do
      set = MapSet.new(["0", "0.1"])
      assert TreePaths.collapse_subtree(set, "0.1") == MapSet.new(["0"])
    end

    test "an unknown path leaves the set alone" do
      set = MapSet.new(["0", "0.1"])
      assert TreePaths.collapse_subtree(set, "7.7") == set
    end
  end
end
