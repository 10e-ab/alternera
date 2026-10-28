defmodule AlterneraProxy.SSL.HostnameMatcherTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.SSL.HostnameMatcher

  doctest HostnameMatcher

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

    # host-pattern-cases.md rows 2 and 3: DNS names compare
    # case-insensitively, and a trailing dot names the same host.
    test "is case-insensitive on both sides and ignores a trailing dot" do
      assert HostnameMatcher.matches_pattern?("API.example.com", "api.example.com")
      assert HostnameMatcher.matches_pattern?("api.example.com", "API.Example.COM")
      assert HostnameMatcher.matches_pattern?("api.example.com.", "api.example.com")
    end
  end

  describe "matches_pattern?/2 - wildcard matching" do
    test "matches a one-label subdomain with a suffix pattern" do
      assert HostnameMatcher.matches_pattern?("api.example.com", "*.example.com")
      assert HostnameMatcher.matches_pattern?("www.example.com", "*.example.com")
      assert HostnameMatcher.matches_pattern?("foo.example.com", "*.example.com")
      assert HostnameMatcher.matches_pattern?("123.example.com", "*.example.com")
    end

    test "does not match base domain with wildcard" do
      # *.example.com should NOT match example.com (no subdomain)
      refute HostnameMatcher.matches_pattern?("example.com", "*.example.com")
    end

    # host-pattern-cases.md row 7: the skip list widened from one label to
    # any depth (feature 044).
    test "matches subdomains at any depth" do
      assert HostnameMatcher.matches_pattern?("foo.api.example.com", "*.example.com")
      assert HostnameMatcher.matches_pattern?("a.b.example.com", "*.example.com")
      assert HostnameMatcher.matches_pattern?("one.two.three.example.com", "*.example.com")
    end

    test "does not match a host that only ends in the same characters" do
      refute HostnameMatcher.matches_pattern?("forms.com", "*.ms.com")
    end

    # host-pattern-cases.md row 11: a one-label suffix is a suffix like any other.
    test "a one-label suffix matches every host below it" do
      assert HostnameMatcher.matches_pattern?("openai.ai", "*.ai")
      refute HostnameMatcher.matches_pattern?("ai", "*.ai")
    end

    test "wildcard matches different domain suffixes" do
      assert HostnameMatcher.matches_pattern?("api.test.org", "*.test.org")
      assert HostnameMatcher.matches_pattern?("www.mysite.net", "*.mysite.net")
    end

    test "wildcard does not match different domains" do
      refute HostnameMatcher.matches_pattern?("api.example.com", "*.other.com")
      refute HostnameMatcher.matches_pattern?("www.example.org", "*.example.com")
    end

    # host-pattern-cases.md row 10.
    test "suffix matching is case-insensitive" do
      assert HostnameMatcher.matches_pattern?("api.EXAMPLE.com", "*.example.com")
      assert HostnameMatcher.matches_pattern?("API.MS.COM", "*.ms.com")
      assert HostnameMatcher.matches_pattern?("api.example.com", "*.Example.com")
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
      refute HostnameMatcher.matches?("internal.com", patterns)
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

      # Any depth below a suffix
      assert HostnameMatcher.matches?("a.b.staging.example.com", patterns)

      # Non-matches: an exact entry covers no subdomain, a suffix not its apex
      refute HostnameMatcher.matches?("example.com", patterns)
      refute HostnameMatcher.matches?("foo.prod.example.com", patterns)
      refute HostnameMatcher.matches?("staging.example.com", patterns)
    end
  end

  describe "edge cases" do
    test "handles single-part hostnames" do
      assert HostnameMatcher.matches_pattern?("localhost", "localhost")
      refute HostnameMatcher.matches_pattern?("localhost", "*.local")
    end

    test "handles IP addresses as exact hosts" do
      assert HostnameMatcher.matches_pattern?("192.168.1.1", "192.168.1.1")
      assert HostnameMatcher.matches_pattern?("::1", "[::1]")
      # host-pattern-cases.md row 25: `*.` before an IPv4 tail is not a DNS
      # suffix; the list refuses it, so it matches nothing.
      refute HostnameMatcher.matches_pattern?("192.168.1.1", "*.168.1.1")
    end

    test "handles long domain names" do
      long_hostname = "very.long.subdomain.chain.example.com"
      assert HostnameMatcher.matches_pattern?(long_hostname, long_hostname)
      assert HostnameMatcher.matches_pattern?(long_hostname, "*.example.com")
      assert HostnameMatcher.matches_pattern?("sub.example.com", "*.example.com")
    end

    test "other wildcard shapes match nothing" do
      refute HostnameMatcher.matches_pattern?("api.example.com", "api.*.com")
      refute HostnameMatcher.matches_pattern?("example.com", "example.*")
      refute HostnameMatcher.matches_pattern?("example.com", "*")
      refute HostnameMatcher.matches_pattern?("api12.ms.com", "^api\\d+\\.ms\\.com$")
      refute HostnameMatcher.matches_pattern?("example.com", "")
    end

    test "an empty hostname matches nothing" do
      refute HostnameMatcher.matches?("", ["*.example.com", "example.com"])
    end
  end
end
