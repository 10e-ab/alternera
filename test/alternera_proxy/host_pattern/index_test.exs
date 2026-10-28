defmodule AlterneraProxy.HostPattern.IndexTest do
  # async: false — one test raises the global log level, which the test
  # build keeps at :none, to see the warning for a skipped entry.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.HostPattern.Index

  # Each entry's value is its own pattern text, so a lookup reads as the
  # patterns that matched, in order.
  defp index(patterns), do: Index.build(Enum.map(patterns, &{&1, &1}))

  describe "lookup/3 (host-pattern-cases.md I1–I6)" do
    test "I1: exact, then suffixes longest first" do
      assert Index.lookup(index(["*.com", "api.ms.com", "*.ms.com"]), "api.ms.com", nil) ==
               ["api.ms.com", "*.ms.com", "*.com"]
    end

    test "I2: any depth, longest suffix first" do
      assert Index.lookup(index(["*.com", "*.ms.com"]), "a.b.ms.com", nil) ==
               ["*.ms.com", "*.com"]
    end

    test "I3: a suffix never matches its apex" do
      assert Index.lookup(index(["*.ms.com"]), "ms.com", nil) == []
    end

    test "I4: suffix before pattern" do
      assert Index.lookup(index(["api-*.ms.com", "*.ms.com"]), "api-1.ms.com", nil) ==
               ["*.ms.com", "api-*.ms.com"]
    end

    test "I5: only the any-host entry for an unrelated host" do
      assert Index.lookup(index([nil, "api.ms.com"]), "other.com", nil) == [nil]
      assert Index.lookup(Index.build([{:any, :anything}]), "other.com", nil) == [:anything]
    end

    test "I6: a port-qualified entry refuses another port and an unknown one" do
      idx = index(["api.ms.com:8443"])
      assert Index.lookup(idx, "api.ms.com", 443) == []
      assert Index.lookup(idx, "api.ms.com", nil) == []
      assert Index.lookup(idx, "api.ms.com", 8443) == ["api.ms.com:8443"]
      assert Index.lookup(idx, "api.ms.com:8443", nil) == ["api.ms.com:8443"]
    end

    test "any-host entries come last; values of one key keep insertion order" do
      idx = Index.build([{"*", :any1}, {"x.com", :a}, {"X.COM.", :b}, {"^x", :re}])
      assert Index.lookup(idx, "x.com", nil) == [:a, :b, :re, :any1]
    end

    test "normalises the host" do
      assert Index.lookup(index(["*.ms.com"]), " A.MS.COM.:443", nil) == ["*.ms.com"]
      assert Index.lookup(index(["[::1]"]), "[0:0:0:0:0:0:0:1]:80", nil) == ["[::1]"]
    end

    test "a nil host gets only the any-host values" do
      assert Index.lookup(index(["*", "x.com"]), nil, nil) == ["*"]
    end
  end

  describe "any_for?/2 (A1–A4)" do
    test "A1: an exact miss is false and needs no cache" do
      idx = index(["api.ms.com"])
      refute Index.any_for?(idx, "other.com")
      refute Index.pattern_tier?(idx)
    end

    test "A2: a suffix hit" do
      idx = index(["*.ms.com"])
      assert Index.any_for?(idx, "a.ms.com")
      refute Index.any_for?(idx, "ms.com")
      refute Index.pattern_tier?(idx)
    end

    test "A3: a pattern miss is false and comes from the pattern tier" do
      idx = index(["api-*.ms.com"])
      refute Index.any_for?(idx, "other.com")
      assert Index.any_for?(idx, "api-1.ms.com")
      assert Index.pattern_tier?(idx)
    end

    test "A4: any-host answers true for anything" do
      idx = index([nil])
      assert Index.any_for?(idx, "anything.example")
      assert Index.any_for?(idx, nil)
    end

    test "ignores ports" do
      assert Index.any_for?(index(["api.ms.com:8443"]), "api.ms.com")
    end
  end

  describe "build/1" do
    test "skips an entry that does not parse, with a warning naming it" do
      previous_level = Logger.level()
      Logger.configure(level: :warning)
      on_exit(fn -> Logger.configure(level: previous_level) end)

      log =
        capture_log(fn ->
          idx = Index.build([{"ms..com", :bad}, {"ok.com", :ok}])
          assert Index.lookup(idx, "ok.com", nil) == [:ok]
        end)

      assert log =~ "ms..com"
    end

    test "accepts parsed patterns" do
      {:ok, parsed} = HostPattern.parse("*.ms.com")
      assert Index.lookup(Index.build([{parsed, 1}]), "a.ms.com", nil) == [1]
    end

    test "empty?/1" do
      assert Index.empty?(Index.build([]))
      refute Index.empty?(index(["x"]))
    end
  end
end
