defmodule AlterneraProxyWeb.Live.Shared.ExpansionIdsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.Live.Shared.ExpansionIds

  # Two UUIDv7s recorded in the same millisecond: identical 48-bit timestamp,
  # so they agree on the first 12 hex characters and differ only in rand_b.
  # Bulk-recorded exchanges look exactly like this, which is why the short id
  # is taken from the end.
  @same_ms_a "019ff6f5-8ad6-745b-ab0f-febdb6c32e12"
  @same_ms_b "019ff6f5-8ad6-7c91-9e22-0a17c4d5e6f7"

  describe "short/1" do
    test "keeps the last 12 hex characters of a UUID" do
      assert ExpansionIds.short(@same_ms_a) == "febdb6c32e12"
    end

    test "distinguishes ids recorded in the same millisecond" do
      # The whole point of using the suffix: these share their first 12 hex
      # characters, so a prefix would collapse them into one id.
      assert String.slice(@same_ms_a, 0, 12) == String.slice(@same_ms_b, 0, 12)
      refute ExpansionIds.short(@same_ms_a) == ExpansionIds.short(@same_ms_b)
    end

    test "downcases so a hand-edited uppercase URL still matches" do
      assert ExpansionIds.short(String.upcase(@same_ms_a)) == "febdb6c32e12"
    end

    test "leaves values that are not UUIDs alone" do
      # The tree params carry group paths through the same helpers.
      assert ExpansionIds.short("g6NJSRJ") == "g6NJSRJ"
      assert ExpansionIds.short("host/GET/200") == "host/GET/200"
      assert ExpansionIds.short("") == ""
    end

    test "leaves UUID-shaped-but-not-hex values alone" do
      assert ExpansionIds.short("zzzzzzzz-8ad6-745b-ab0f-febdb6c32e12") ==
               "zzzzzzzz-8ad6-745b-ab0f-febdb6c32e12"
    end
  end

  describe "to_param/2" do
    test "shortens, sorts, and joins" do
      param = ExpansionIds.to_param(MapSet.new([@same_ms_a, @same_ms_b]), 50)

      # Ordered by the FULL ids (@same_ms_a sorts first), not by the random
      # suffixes — sorting the short ids would make the cap below discard an
      # arbitrary subset instead of the chronologically latest.
      assert @same_ms_a < @same_ms_b
      assert param == "febdb6c32e12,0a17c4d5e6f7"
    end

    test "the cap keeps the chronologically earliest ids" do
      # UUIDv7s sort chronologically, so capping on the full id is the same as
      # keeping the oldest expansions — a stable, explicable choice.
      early = "019ff6f5-0000-745b-ab0f-aaaaaaaaaaaa"
      late = "019ff6f5-9999-745b-ab0f-bbbbbbbbbbbb"

      assert ExpansionIds.to_param(MapSet.new([early, late]), 1) == "aaaaaaaaaaaa"
    end

    test "returns an empty string for an empty set" do
      assert ExpansionIds.to_param(MapSet.new(), 50) == ""
    end

    test "caps the number of ids" do
      set =
        MapSet.new(
          for i <- 1..10, do: "019ff6f5-8ad6-745b-ab0f-#{String.pad_leading("#{i}", 12, "0")}"
        )

      assert ExpansionIds.to_param(set, 3) |> String.split(",") |> length() == 3
    end

    test "passes group paths through unshortened" do
      assert ExpansionIds.to_param(MapSet.new(["g6NJSRJ"]), 50) == "g6NJSRJ"
    end
  end

  describe "resolve/2" do
    test "returns the full id for a short id in the set" do
      set = MapSet.new(["febdb6c32e12"])

      assert ExpansionIds.resolve(set, [@same_ms_a]) == MapSet.new([@same_ms_a])
    end

    test "still matches full ids, so older bookmarked links keep working" do
      set = MapSet.new([@same_ms_a])

      assert ExpansionIds.resolve(set, [@same_ms_a]) == MapSet.new([@same_ms_a])
    end

    test "drops ids that are not on the page, like the intersection it replaces" do
      set = MapSet.new(["febdb6c32e12"])

      assert ExpansionIds.resolve(set, [@same_ms_b]) == MapSet.new()
    end

    test "is empty for an empty set" do
      assert ExpansionIds.resolve(MapSet.new(), [@same_ms_a]) == MapSet.new()
    end

    test "compares non-string ids as strings" do
      set = MapSet.new(["123"])

      assert ExpansionIds.resolve(set, [123]) == MapSet.new(["123"])
    end
  end

  describe "upgrade/2" do
    test "swaps a short id for the full id of a loaded row" do
      set = MapSet.new(["febdb6c32e12"])

      assert ExpansionIds.upgrade(set, [@same_ms_a]) == MapSet.new([@same_ms_a])
    end

    test "keeps ids whose page has not loaded yet" do
      # This is what separates it from resolve/2: at mount the page is empty and
      # dropping these would lose the expansion the link was restoring.
      set = MapSet.new(["febdb6c32e12"])

      assert ExpansionIds.upgrade(set, []) == set
    end

    test "leaves full ids untouched" do
      set = MapSet.new([@same_ms_a])

      assert ExpansionIds.upgrade(set, [@same_ms_a]) == set
    end

    test "upgrades only what the loaded rows account for" do
      set = MapSet.new(["febdb6c32e12", "0a17c4d5e6f7"])

      assert ExpansionIds.upgrade(set, [@same_ms_a]) ==
               MapSet.new([@same_ms_a, "0a17c4d5e6f7"])
    end
  end

  describe "parse/1" do
    test "splits on commas and ignores blanks" do
      assert ExpansionIds.parse("a,,b") == MapSet.new(["a", "b"])
    end

    test "is empty for nil, empty, and non-binary values" do
      assert ExpansionIds.parse(nil) == MapSet.new()
      assert ExpansionIds.parse("") == MapSet.new()
      assert ExpansionIds.parse(123) == MapSet.new()
    end
  end

  test "a full round trip through the URL restores the full id" do
    expanded = MapSet.new([@same_ms_a, @same_ms_b])
    loaded = [@same_ms_a, @same_ms_b]

    restored =
      expanded
      |> ExpansionIds.to_param(50)
      |> ExpansionIds.parse()
      |> ExpansionIds.resolve(loaded)

    assert restored == expanded
  end
end
