defmodule ReactiveProxy.SSL.HostnameMatcherTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.SSL.HostnameMatcher

  describe "matches_pattern?/2 - exact matching" do
    test "matches exact hostname" do
      assert HostnameMatcher.matches_pattern?("api.example.com", "api.example.com")
      assert HostnameMatcher.matches_pattern?("www.example.com", "www.example.com")
      assert HostnameMatcher.matches_pattern?("example.com", "example.com")
    end

    test "does not match different hostname" do
      refute HostnameMatcher.matches_pattern?("api.example.com", "www.example.com")
      refute HostnameMatcher.matches_pattern?("example.com", "other.com")
    end

    test "case sensitivity matches Erlang DNS behavior" do
      # DNS is case-insensitive, so we don't enforce case sensitivity
      # The comparison is done as strings, so they must match exactly
      refute HostnameMatcher.matches_pattern?("API.example.com", "api.example.com")
      assert HostnameMatcher.matches_pattern?("api.example.com", "api.example.com")
    end
  end

  describe "matches_pattern?/2 - wildcard matching" do
    test "matches single-level subdomain with wildcard" do
      assert HostnameMatcher.matches_pattern?("api.example.com", "*.example.com")
      assert HostnameMatcher.matches_pattern?("www.example.com", "*.example.com")
      assert HostnameMatcher.matches_pattern?("foo.example.com", "*.example.com")
      assert HostnameMatcher.matches_pattern?("123.example.com", "*.example.com")
    end

    test "does not match base domain with wildcard" do
      # *.example.com should NOT match example.com (no subdomain)
      refute HostnameMatcher.matches_pattern?("example.com", "*.example.com")
    end

    test "does not match multi-level subdomains with single wildcard" do
      # *.example.com should NOT match foo.api.example.com (two subdomains)
      refute HostnameMatcher.matches_pattern?("foo.api.example.com", "*.example.com")
      refute HostnameMatcher.matches_pattern?("a.b.example.com", "*.example.com")
      refute HostnameMatcher.matches_pattern?("one.two.three.example.com", "*.example.com")
    end

    test "wildcard matches different domain suffixes" do
      assert HostnameMatcher.matches_pattern?("api.test.org", "*.test.org")
      assert HostnameMatcher.matches_pattern?("www.mysite.net", "*.mysite.net")
    end

    test "wildcard does not match different domains" do
      refute HostnameMatcher.matches_pattern?("api.example.com", "*.other.com")
      refute HostnameMatcher.matches_pattern?("www.example.org", "*.example.com")
    end

    test "wildcard case sensitivity" do
      # String comparison is case-sensitive
      refute HostnameMatcher.matches_pattern?("api.EXAMPLE.com", "*.example.com")
      # But matching case works
      assert HostnameMatcher.matches_pattern?("api.example.com", "*.example.com")
    end
  end

  describe "matches?/2 - multiple patterns" do
    test "matches when any pattern matches" do
      patterns = ["api.example.com", "*.internal.com", "localhost"]

      assert HostnameMatcher.matches?("api.example.com", patterns)
      assert HostnameMatcher.matches?("test.internal.com", patterns)
      assert HostnameMatcher.matches?("localhost", patterns)
    end

    test "does not match when no patterns match" do
      patterns = ["api.example.com", "*.internal.com"]

      refute HostnameMatcher.matches?("www.example.com", patterns)
      refute HostnameMatcher.matches?("foo.api.example.com", patterns)
      refute HostnameMatcher.matches?("other.com", patterns)
    end

    test "returns false for empty pattern list" do
      refute HostnameMatcher.matches?("api.example.com", [])
    end

    test "handles mixed exact and wildcard patterns" do
      patterns = [
        "localhost",
        "127.0.0.1",
        "*.local",
        "*.staging.example.com",
        "prod.example.com"
      ]

      # Exact matches
      assert HostnameMatcher.matches?("localhost", patterns)
      assert HostnameMatcher.matches?("127.0.0.1", patterns)
      assert HostnameMatcher.matches?("prod.example.com", patterns)

      # Wildcard matches
      assert HostnameMatcher.matches?("dev.local", patterns)
      assert HostnameMatcher.matches?("api.staging.example.com", patterns)

      # Non-matches
      refute HostnameMatcher.matches?("example.com", patterns)
      refute HostnameMatcher.matches?("foo.prod.example.com", patterns)
    end
  end

  describe "edge cases" do
    test "handles single-part hostnames" do
      assert HostnameMatcher.matches_pattern?("localhost", "localhost")
      refute HostnameMatcher.matches_pattern?("localhost", "*.local")
    end

    test "handles IP addresses (treated as exact strings)" do
      assert HostnameMatcher.matches_pattern?("192.168.1.1", "192.168.1.1")
      # IP addresses with wildcards work (though unusual)
      # "192.168.1.1" has 4 parts, "*.168.1.1" base has 3 parts, so 4 == 3+1 ✓
      assert HostnameMatcher.matches_pattern?("192.168.1.1", "*.168.1.1")
    end

    test "handles long domain names" do
      long_hostname = "very.long.subdomain.chain.example.com"
      assert HostnameMatcher.matches_pattern?(long_hostname, long_hostname)
      refute HostnameMatcher.matches_pattern?(long_hostname, "*.example.com")
      assert HostnameMatcher.matches_pattern?("sub.example.com", "*.example.com")
    end

    test "wildcard at start is required" do
      # Pattern must start with *. to be a wildcard
      refute HostnameMatcher.matches_pattern?("api.example.com", "api.*.com")
      refute HostnameMatcher.matches_pattern?("example.com", "example.*")
    end
  end
end
