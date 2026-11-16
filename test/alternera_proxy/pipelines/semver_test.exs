defmodule AlterneraProxy.Pipelines.SemverTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Semver

  @versions ["0.0.3", "0.4.2", "1.0.0", "1.4.0", "1.4.2", "1.10.0", "2.0.0"]

  test "reads MAJOR.MINOR.PATCH only" do
    assert Semver.parse("1.4.2") == {:ok, {1, 4, 2}}
    assert Semver.parse(" 0.0.0 ") == {:ok, {0, 0, 0}}

    for bad <- ["1.4", "1.4.2.1", "01.4.2", "1.4.x", "v1.4.2", "1.4.2-rc1", "", nil] do
      assert {:error, _message} = Semver.parse(bad), inspect(bad)
    end
  end

  test "a range picks the highest version it matches" do
    for {range, expected} <- [
          {"^1.4", "1.10.0"},
          {"^1.4.2", "1.10.0"},
          {"~1.4", "1.4.2"},
          {"~1.4.0", "1.4.2"},
          {"1", "1.10.0"},
          {"1.x", "1.10.0"},
          {"1.4", "1.4.2"},
          {"1.4.x", "1.4.2"},
          {"1.4.0", "1.4.0"},
          {"^0.4.1", "0.4.2"},
          {"^0.0.3", "0.0.3"},
          {"*", "2.0.0"}
        ] do
      assert Semver.best(@versions, range) == {:ok, expected}, range
    end

    assert Semver.best(@versions, "^3") == :none
    assert Semver.best(@versions, "1.4.1") == :none
  end

  test "a range that does not read is an error" do
    for bad <- ["abc", "^", "1.x.2", "01.2", "^1.x", ">=1.0.0"] do
      assert {:error, message} = Semver.parse_range(bad), bad
      assert message =~ "not a version range"
    end
  end

  test "draft and empty are no range" do
    assert Semver.draft?("draft")
    assert Semver.draft?(" ")
    assert Semver.draft?(nil)
    refute Semver.draft?("^1.0")
  end

  test "suggests the next version" do
    assert Semver.next(@versions, :major) == "3.0.0"
    assert Semver.next(@versions, :minor) == "2.1.0"
    assert Semver.next(@versions, :patch) == "2.0.1"
    assert Semver.next([], :minor) == "1.0.0"
    assert Semver.next([], :patch) == "0.0.1"
  end

  test "sorts highest first" do
    assert Semver.sort_desc(["1.4.0", "1.10.0", "1.9.9"]) == ["1.10.0", "1.9.9", "1.4.0"]
  end
end
