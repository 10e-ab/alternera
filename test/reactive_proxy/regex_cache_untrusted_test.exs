defmodule ReactiveProxy.RegexCacheUntrustedTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.RegexCache

  describe "match_untrusted/2" do
    test "matches like a compiled pattern would" do
      assert {:ok, true} =
               RegexCache.match_untrusted("/api/users/\\d+$", "https://h/api/users/12")

      assert {:ok, false} = RegexCache.match_untrusted("^/admin", "https://h/api/users/12")
    end

    test "an invalid pattern is an error, not a raise" do
      assert {:error, _reason} = RegexCache.match_untrusted("[invalid(", "anything")
    end

    test "a match that runs past the limit is an error" do
      assert {:error, :match_limit} =
               RegexCache.match_untrusted("(a+)+$", String.duplicate("a", 40) <> "b")
    end

    test "nothing is put in the cache" do
      pattern = "untrusted#{System.unique_integer([:positive])}"

      assert {:ok, false} = RegexCache.match_untrusted(pattern, "subject")
      assert :ets.lookup(:routing_rules_cache, {:regex, pattern, ""}) == []

      # The cached entry point does keep its patterns.
      assert {:ok, _regex} = RegexCache.compile(pattern)
      assert [{_key, _regex}] = :ets.lookup(:routing_rules_cache, {:regex, pattern, ""})
    end
  end
end
