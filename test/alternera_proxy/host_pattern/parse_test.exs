defmodule AlterneraProxy.HostPattern.ParseTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.HostPatternCases

  doctest AlterneraProxy.HostPattern

  describe "match?/3 over host-pattern-cases.md rows 1–26" do
    for %{row: row, pattern: pattern, host: host, port: port, expected: expected} <-
          HostPatternCases.match_rows() do
      test "row #{row}: #{inspect(pattern)} vs #{inspect(host)} port #{inspect(port)}" do
        assert HostPattern.match?(unquote(pattern), unquote(host), unquote(port)) ==
                 unquote(expected)

        {:ok, parsed} = HostPattern.parse(unquote(pattern))

        assert HostPattern.match?(parsed, unquote(host), unquote(port)) == unquote(expected)
      end
    end

    test "every row's pattern parses to the tier the table names" do
      for %{row: row, pattern: pattern, tier: tier} <- HostPatternCases.match_rows() do
        assert {:ok, parsed} = HostPattern.parse(pattern), "row #{row}"
        assert HostPattern.tier(parsed) == tier, "row #{row}"
      end
    end
  end

  describe "validate/2 over rows 25, 27–30" do
    for %{row: row, pattern: pattern, tiers: tiers, expected: expected} <-
          HostPatternCases.validate_rows() do
      test "row #{row}: #{inspect(pattern)} tiers #{inspect(tiers)}" do
        opts = if unquote(tiers), do: [tiers: unquote(tiers)], else: []
        assert HostPattern.validate(unquote(pattern), opts) == unquote(Macro.escape(expected))
      end
    end

    test "the pattern tier written without a leading *. is :tier, not :syntax" do
      assert HostPattern.validate("api-*.ms.com", tiers: [:exact, :suffix]) == {:error, :tier}
      assert HostPattern.validate("^api$", tiers: [:exact, :suffix]) == {:error, :tier}
    end

    test "lists accept the shapes they keep" do
      for entry <- ["x", "*.x", "*.ai", "[::1]", "ms.com", "10.0.0.1", "API.MS.COM."] do
        assert HostPattern.validate(entry, tiers: [:exact, :suffix]) == :ok, entry
      end

      for entry <- ["**.x", "api-*.ms.com", "", nil, "*"] do
        assert {:error, _} = HostPattern.validate(entry, tiers: [:exact, :suffix]), inspect(entry)
      end
    end

    test "accepts parsed values" do
      {:ok, parsed} = HostPattern.parse("*.ms.com")
      assert HostPattern.validate(parsed) == :ok
      assert HostPattern.validate(parsed, tiers: [:exact]) == {:error, :tier}
      assert HostPattern.validate({:exact, "x", 0}) == {:error, :syntax}
    end
  end

  describe "parse/1" do
    test "rows 13 and 14: the catch-all spellings are :any" do
      for text <- [nil, "", "  ", "*", ".*", "^.*$", " * "] do
        assert HostPattern.parse(text) == {:ok, :any}, inspect(text)
      end
    end

    test "downcases, trims and strips one trailing dot" do
      assert HostPattern.parse("  API.Ms.COM.  ") == {:ok, {:exact, "api.ms.com", nil}}
      assert HostPattern.parse("*.MS.com.") == {:ok, {:suffix, "ms.com", nil}}
      assert HostPattern.parse("ms.com..") == {:error, :syntax}
    end

    test "splits a port" do
      assert HostPattern.parse("api.ms.com:8443") == {:ok, {:exact, "api.ms.com", 8443}}
      assert HostPattern.parse("*.ms.com:8443") == {:ok, {:suffix, "ms.com", 8443}}
      assert {:ok, {:pattern, _, 8443}} = HostPattern.parse("api-*.ms.com:8443")
      assert {:ok, {:pattern, _, 8443}} = HostPattern.parse("^api\\d+$:8443")
      assert {:ok, {:pattern, _, 8443}} = HostPattern.parse("*:8443")
    end

    test "refuses a bad port" do
      for text <- ["ms.com:0", "ms.com:65536", "ms.com:abc", "ms.com:"] do
        assert HostPattern.parse(text) == {:error, :syntax}, text
      end
    end

    test "IPv4 and IPv6 literals are exact" do
      assert HostPattern.parse("10.0.0.1") == {:ok, {:exact, "10.0.0.1", nil}}
      assert HostPattern.parse("[::1]") == {:ok, {:exact, "::1", nil}}
      assert HostPattern.parse("::1") == {:ok, {:exact, "::1", nil}}
      assert HostPattern.parse("[::1]:8443") == {:ok, {:exact, "::1", 8443}}
      assert HostPattern.parse("[2001:DB8::0:1]") == {:ok, {:exact, "2001:db8::1", nil}}
      assert HostPattern.parse("[ms.com]") == {:error, :syntax}
      assert HostPattern.parse("1::2::3") == {:error, :syntax}
    end

    test "suffix: one label after the star is enough, a numeric tail is not a suffix" do
      assert HostPattern.parse("*.ai") == {:ok, {:suffix, "ai", nil}}
      assert {:ok, {:pattern, _, nil}} = HostPattern.parse("*.0.0.1")
      assert {:ok, {:pattern, _, nil}} = HostPattern.parse("*.*.ms.com")
    end

    test "label grammar" do
      for bad <- [
            ".ms.com",
            "ms..com",
            "-ms.com",
            "ms-.com",
            "ms_x.com",
            "m s.com",
            "*..com",
            "**.ms.com",
            String.duplicate("a", 64) <> ".com",
            Enum.map_join(1..127, ".", fn _ -> "ab" end)
          ] do
        assert HostPattern.parse(bad) == {:error, :syntax}, bad
      end

      assert {:ok, {:exact, _, nil}} = HostPattern.parse(String.duplicate("a", 63) <> ".com")
      assert {:ok, {:exact, _, nil}} = HostPattern.parse("x")
    end

    test "globs keep the label grammar with * read as a letter" do
      assert {:ok, {:pattern, _, nil}} = HostPattern.parse("*-prod.*.ms.com")
      assert HostPattern.parse("api_*.ms.com") == {:error, :syntax}
      assert HostPattern.parse("-*.ms.com") == {:error, :syntax}
    end

    test "a regex that does not compile is :syntax" do
      assert HostPattern.parse("^api(") == {:error, :syntax}
    end

    test "a regex is not downcased, and matches case-insensitively" do
      assert {:ok, {:pattern, regex, nil}} = HostPattern.parse("^API\\D+$")
      assert Regex.source(regex) == "^API\\D+$"
      assert HostPattern.match?("^API\\D+$", "api.ms.com", nil)
      refute HostPattern.match?("^API\\D+$", "api1", nil)
    end
  end

  describe "tier/1" do
    test "names the tier" do
      assert HostPattern.tier(:any) == :any
      assert HostPattern.tier({:exact, "x", nil}) == :exact
      assert HostPattern.tier({:suffix, "x", 1}) == :suffix
      {:ok, parsed} = HostPattern.parse("^x$")
      assert HostPattern.tier(parsed) == :pattern
    end
  end

  describe "to_string/1" do
    test "canonical text, read back to the same pattern" do
      for {text, canonical} <- [
            {nil, nil},
            {"*", nil},
            {"^.*$", nil},
            {"API.ms.com.", "api.ms.com"},
            {"api.ms.com:8443", "api.ms.com:8443"},
            {"*.MS.com", "*.ms.com"},
            {"*.ms.com:8443", "*.ms.com:8443"},
            {"::1", "[::1]"},
            {"[::1]:8443", "[::1]:8443"},
            {"API-*.ms.com", "api-*.ms.com"},
            {"*-prod.*.ms.com:81", "*-prod.*.ms.com:81"},
            {"*.0.0.1", "*.0.0.1"},
            {"*:8443", "*:8443"},
            {"^api\\d+\\.ms\\.com$", "^api\\d+\\.ms\\.com$"}
          ] do
        {:ok, parsed} = HostPattern.parse(text)
        assert HostPattern.to_string(parsed) == canonical, inspect(text)
        assert HostPattern.parse(canonical) == {:ok, parsed}, inspect(text)
      end
    end
  end

  describe "normalize/1" do
    test "trims, strips brackets and port, downcases, strips trailing dots" do
      assert HostPattern.normalize(" API.MS.COM.:443 ") == "api.ms.com"
      assert HostPattern.normalize("[::1]:8080") == "::1"
      assert HostPattern.normalize("[0:0:0:0:0:0:0:1]") == "::1"
      assert HostPattern.normalize(~c"Sni.Example.") == "sni.example"
      assert HostPattern.normalize("") == nil
      assert HostPattern.normalize(nil) == nil
    end

    # An already-normal host takes a shortcut past the trim/downcase/split;
    # every host one character away from it must still be normalised.
    test "a host one character from normal still goes the full way" do
      assert HostPattern.normalize("mule.local") == "mule.local"
      assert HostPattern.normalize("alternera-api.acme.test") == "alternera-api.acme.test"
      assert HostPattern.normalize("10.0.0.1") == "10.0.0.1"
      assert HostPattern.normalize(".a") == ".a"
      assert HostPattern.normalize("Mule.local") == "mule.local"
      assert HostPattern.normalize("mule.locaL") == "mule.local"
      assert HostPattern.normalize("mule.local.") == "mule.local"
      assert HostPattern.normalize("mule.local:443") == "mule.local"
      assert HostPattern.normalize(" mule.local") == "mule.local"
      assert HostPattern.normalize("mule.local\t") == "mule.local"
      assert HostPattern.normalize("::1") == "::1"
      assert HostPattern.normalize("my_host") == "my_host"
      assert HostPattern.normalize("bücher.example") == "bücher.example"
      assert HostPattern.normalize("BÜCHER.example") == "bücher.example"
      assert HostPattern.normalize(".") == nil
      assert HostPattern.normalize("..") == nil
    end

    test "split_host/1 reports no port for an already-normal host" do
      assert HostPattern.split_host("mule.local") == {"mule.local", nil}
      assert HostPattern.split_host("mule.local:8443") == {"mule.local", 8443}
    end
  end

  describe "match?/3 edges" do
    test "a nil or empty host matches only :any" do
      assert HostPattern.match?(nil, nil, nil)
      assert HostPattern.match?("*", "", nil)
      refute HostPattern.match?("*.ms.com", nil, nil)
      refute HostPattern.match?("ms.com", "", nil)
    end

    test "an explicit port wins over the host's own" do
      assert HostPattern.match?("ms.com:8443", "ms.com:443", 8443)
      refute HostPattern.match?("ms.com:8443", "ms.com:8443", 443)
      assert HostPattern.match?("ms.com:8443", "ms.com:8443", nil)
    end

    test "a pattern without a port matches every port" do
      assert HostPattern.match?("*.ms.com", "a.ms.com", 1)
      assert HostPattern.match?("ms.com", "ms.com", 65_535)
    end

    test "a pattern that does not parse matches nothing" do
      refute HostPattern.match?("ms..com", "ms..com", nil)
    end
  end

  describe "glob size" do
    # Each `*` becomes `.*`; k of them can backtrack ~n^k steps against a
    # client-chosen host, so a glob holds at most four.
    test "four stars parse, five are refused" do
      assert {:ok, {:pattern, _, nil}} = HostPattern.parse("*a*b*c*.example.com")
      assert {:error, :syntax} = HostPattern.parse("*a*b*c*d*.example.com")
    end
  end

  test "a ^ regex longer than 512 bytes is refused" do
    assert {:ok, {:pattern, _, nil}} = HostPattern.parse("^" <> String.duplicate("a", 500) <> "$")
    assert {:error, :syntax} = HostPattern.parse("^" <> String.duplicate("a", 520) <> "$")
  end

  describe "a glob-shaped regex written back by to_string/1" do
    # `^.*\\.ms\\.com$` is the source a glob compiles to, so to_string/1
    # writes it back as glob text, and `*.ms.com` parses as a suffix. The two
    # take different paths through the matcher; they must still agree.
    test "matches every host the original regex matches, and no other" do
      {:ok, regex} = HostPattern.parse("^.*\\.ms\\.com$")
      written = HostPattern.to_string(regex)
      {:ok, reparsed} = HostPattern.parse(written)

      for host <- ~w(a.ms.com a.b.ms.com API.MS.COM ms.com forms.com ms.com.evil.org) do
        assert HostPattern.match?(reparsed, host, nil) == HostPattern.match?(regex, host, nil),
               "#{written} and the regex disagree on #{host}"
      end
    end
  end

  describe "regex tier edge cases" do
    # The rule Pipelines.Matcher had (`^(.+):(\\d+)$`): a trailing `:digits`
    # is the port, even without a closing `$`; a `:` followed by a regex
    # token is part of the regex.
    test "a trailing :digits is the port, a :\\d+ is regex" do
      assert {:ok, {:pattern, _, 80}} = HostPattern.parse("^foo:80")
      assert {:ok, {:pattern, _, 8443}} = HostPattern.parse("^api\\.ms\\.com$:8443")
      assert {:ok, {:pattern, _, nil}} = HostPattern.parse("^a:\\d+$")
    end

    # Operator-written regex meets a client-chosen host: a catastrophic
    # pattern must give up under RegexCache's step limit and answer no
    # match, quickly, rather than hang the request.
    test "a catastrophically backtracking regex answers no match, fast" do
      {:ok, pattern} = HostPattern.parse("^(a+)+$")
      host = String.duplicate("a", 60) <> "b"

      {micros, result} = :timer.tc(fn -> HostPattern.match?(pattern, host, nil) end)

      refute result
      assert micros < 1_000_000
    end
  end
end
