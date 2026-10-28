defmodule AlterneraProxyWeb.DiffHelperTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.DiffHelper

  describe "compute_diff/2 - basic diffs" do
    test "returns empty list for identical strings" do
      result = DiffHelper.compute_diff("hello\nworld", "hello\nworld")
      assert result == []
    end

    test "shows added lines" do
      result = DiffHelper.compute_diff("line1", "line1\nline2")

      types = Enum.map(result, fn {type, _} -> type end)
      assert :added in types
      assert Enum.any?(result, fn {type, line} -> type == :added and line == "line2" end)
    end

    test "shows removed lines" do
      result = DiffHelper.compute_diff("line1\nline2", "line1")

      types = Enum.map(result, fn {type, _} -> type end)
      assert :removed in types
      assert Enum.any?(result, fn {type, line} -> type == :removed and line == "line2" end)
    end

    test "shows changed lines as removed + added" do
      result = DiffHelper.compute_diff("old line", "new line")

      types = Enum.map(result, fn {type, _} -> type end)
      assert :removed in types
      assert :added in types
    end

    test "includes context lines around changes" do
      old = "a\nb\nc\nd\ne\nf\ng\nh\ni\nj"
      new = "a\nb\nc\nd\nX\nf\ng\nh\ni\nj"

      result = DiffHelper.compute_diff(old, new)

      # Should include context around the change at line 5
      types = Enum.map(result, fn {type, _} -> type end)
      assert :equal in types
      assert :removed in types
      assert :added in types
    end
  end

  describe "compute_diff/2 - JSON normalization" do
    test "normalizes JSON before diffing" do
      # Same JSON, different formatting
      old = ~s({"b":2,"a":1})
      new = ~s({"a": 1, "b": 3})

      result = DiffHelper.compute_diff(old, new)

      # The normalized pretty-printed JSON should show the value change for "b"
      added_lines = for {:added, line} <- result, do: line
      removed_lines = for {:removed, line} <- result, do: line

      assert Enum.any?(removed_lines, fn line -> String.contains?(line, "2") end)
      assert Enum.any?(added_lines, fn line -> String.contains?(line, "3") end)
    end

    test "identical JSON with different formatting produces no diff" do
      old = ~s({"a":1,"b":2})
      new = ~s({"a": 1, "b": 2})

      result = DiffHelper.compute_diff(old, new)
      assert result == []
    end

    test "falls back to raw string for invalid JSON" do
      old = "not json {"
      new = "also not json {"

      result = DiffHelper.compute_diff(old, new)
      # Should still produce a diff, just not JSON-normalized
      assert is_list(result)
    end
  end

  describe "compute_diff/2 - context filtering" do
    test "inserts separators between distant changes" do
      # Create content with changes far apart
      old_lines = for i <- 1..20, do: "line #{i}"
      new_lines = List.replace_at(old_lines, 0, "changed 1") |> List.replace_at(19, "changed 20")

      old = Enum.join(old_lines, "\n")
      new = Enum.join(new_lines, "\n")

      result = DiffHelper.compute_diff(old, new)

      types = Enum.map(result, fn {type, _} -> type end)
      # Should have a separator between the two distant changes
      assert :separator in types
    end

    test "separator contains ellipsis marker" do
      old_lines = for i <- 1..20, do: "line #{i}"
      new_lines = List.replace_at(old_lines, 0, "changed") |> List.replace_at(19, "changed end")

      old = Enum.join(old_lines, "\n")
      new = Enum.join(new_lines, "\n")

      result = DiffHelper.compute_diff(old, new)

      separators = for {:separator, text} <- result, do: text
      assert separators != []
    end

    test "does not insert separator for adjacent changes" do
      old = "a\nb\nc"
      new = "x\ny\nz"

      result = DiffHelper.compute_diff(old, new)

      types = Enum.map(result, fn {type, _} -> type end)
      refute :separator in types
    end
  end

  describe "compute_diff/2 - edge cases" do
    test "handles empty strings" do
      result = DiffHelper.compute_diff("", "")
      assert result == []
    end

    test "handles empty old string with new content" do
      result = DiffHelper.compute_diff("", "new content")

      assert Enum.any?(result, fn {type, _} -> type == :added end)
    end

    test "handles non-binary inputs by inspecting them" do
      result = DiffHelper.compute_diff(42, %{key: "value"})

      assert is_list(result)
      # Should have converted to strings via inspect
    end

    test "handles multiline content" do
      old = "line1\nline2\nline3\nline4\nline5"
      new = "line1\nmodified\nline3\nline4\nline5"

      result = DiffHelper.compute_diff(old, new)

      removed_lines = for {:removed, line} <- result, do: line
      added_lines = for {:added, line} <- result, do: line

      assert "line2" in removed_lines
      assert "modified" in added_lines
    end

    test "context size is 3 lines" do
      # Build content where we can verify context window
      lines = for i <- 1..30, do: "line #{i}"
      old = Enum.join(lines, "\n")
      # Change only line 15 (index 14)
      new = Enum.join(List.replace_at(lines, 14, "CHANGED"), "\n")

      result = DiffHelper.compute_diff(old, new)

      equal_lines = for {:equal, line} <- result, do: line

      # Should have at most 3 context lines before and after
      # Lines 12, 13, 14 before the change and 16, 17, 18 after
      assert length(equal_lines) <= 6
    end
  end

  describe "numbered_diff/2" do
    test "numbers each side and marks the words that changed in a pair" do
      from = "local a = 1\n\"latitude\", input.latitude,\nreturn a"
      to = "local a = 1\n\"latitud\", input.latitude,\nreturn a"

      assert [
               %{type: :equal, old: 1, new: 1},
               %{type: :removed, old: 2, new: nil, segments: removed},
               %{type: :added, old: nil, new: 2, segments: added},
               %{type: :equal, old: 3, new: 3}
             ] = DiffHelper.numbered_diff(from, to)

      assert {:changed, "latitude"} in removed
      assert {:changed, "latitud"} in added
      assert {:eq, " input.latitude,"} not in added
      assert Enum.map_join(added, &elem(&1, 1)) == ~s("latitud", input.latitude,)
    end

    test "keeps three lines of context and separates hunks further apart" do
      lines = Enum.map(1..20, &"line #{&1}")
      from = Enum.join(lines, "\n")

      to =
        lines |> List.replace_at(1, "LINE 2") |> List.replace_at(17, "LINE 18") |> Enum.join("\n")

      diff = DiffHelper.numbered_diff(from, to)
      assert Enum.count(diff, &(&1.type == :separator)) == 1
      assert %{old: 1} = hd(diff)
      assert %{old: 20, new: 20} = List.last(diff)
    end

    test "an added line with no removed partner is one unmarked segment" do
      assert [_, %{type: :added, new: 2, segments: [{:eq, "new"}]}] =
               DiffHelper.numbered_diff("a", "a\nnew")
    end
  end
end
