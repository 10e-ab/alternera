defmodule AlterneraProxy.HostPattern.UpgradeTest do
  @moduledoc """
  The restricted Host field (`HostPattern.validate_match_host/1`) and the
  rewrite of what was stored before it (`HostPattern.Upgrade`): a port
  becomes a Port condition, a regex spelling one host becomes that host,
  a `host` condition naming one host moves into the field, and anything
  else is unconvertible.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.HostPattern.Upgrade

  doctest AlterneraProxy.HostPattern.Upgrade

  @port443 %{"type" => "port", "operator" => "equals", "value" => 443}

  defp host(operator, value), do: %{"type" => "host", "operator" => operator, "value" => value}

  describe "validate_match_host/1" do
    test "any host, an exact host and a suffix are accepted" do
      for pattern <- [
            nil,
            "",
            "*",
            " * ",
            "api.example.com",
            "API.Example.com.",
            "*.example.com",
            "*.com",
            "10.0.0.1",
            "::1",
            "[::1]"
          ] do
        assert HostPattern.validate_match_host(pattern) == :ok, inspect(pattern)
      end
    end

    test "a port is refused on every shape" do
      for pattern <- ["api.example.com:8443", "*.example.com:443", "*:8443", "[::1]:8080"] do
        assert HostPattern.validate_match_host(pattern) == {:error, :port}, pattern
      end
    end

    test "globs and regular expressions are refused, the regex spellings of any host too" do
      for pattern <- [
            "api-*.example.com",
            "*.*.internal",
            "localhost*",
            "^api\\.example\\.com$",
            "^.*$",
            ".*"
          ] do
        assert HostPattern.validate_match_host(pattern) == {:error, :tier}, pattern
      end
    end

    test "what does not parse is a syntax error" do
      assert HostPattern.validate_match_host("example..com") == {:error, :syntax}
      assert HostPattern.validate_match_host(42) == {:error, :syntax}
    end

    test "the message names the way out" do
      assert HostPattern.match_host_message("a.com:443", :port) =~ "Port condition"
      assert HostPattern.match_host_message("a-*.com", :tier) =~ "*.example.com"
    end
  end

  describe "upgrade/2, the host" do
    test "a port becomes a Port condition, once" do
      assert Upgrade.upgrade("mule.local:443", []) == {:ok, "mule.local", [@port443]}
      assert Upgrade.upgrade("mule.local:443", [@port443]) == {:ok, "mule.local", [@port443]}
      assert Upgrade.upgrade("*.example.com:443", nil) == {:ok, "*.example.com", [@port443]}
      assert Upgrade.upgrade("*:443", []) == {:ok, :any, [@port443]}
    end

    test "a test's index-keyed map keeps its keys; the Port condition takes the next number" do
      method = %{"type" => "method", "value" => "GET"}

      assert Upgrade.upgrade("a.example.com:443", %{"cond_3" => method, "1" => method}) ==
               {:ok, "a.example.com", %{"cond_3" => method, "1" => method, "4" => @port443}}

      # Nothing to rewrite: the map comes back as it was, odd keys and all.
      assert Upgrade.upgrade(nil, %{"method" => "POST"}) == {:ok, :any, %{"method" => "POST"}}
    end

    test "a regex spelling one host becomes that host" do
      assert Upgrade.upgrade("^hello\\.com$", []) == {:ok, "hello.com", []}
      assert Upgrade.upgrade("^Api\\.Example\\.com(:\\d+)?$", []) == {:ok, "api.example.com", []}
      assert Upgrade.upgrade("^st047\\-smoke\\.test$", []) == {:ok, "st047-smoke.test", []}
    end

    test "every spelling of any host becomes any host" do
      for pattern <- [nil, "", "*", ".*", "^.*$"] do
        assert Upgrade.upgrade(pattern, []) == {:ok, :any, []}, inspect(pattern)
      end
    end

    test "an exact host or a suffix stays as it is" do
      assert Upgrade.upgrade("api.example.com", []) == {:ok, "api.example.com", []}
      assert Upgrade.upgrade("*.example.com", []) == {:ok, "*.example.com", []}
    end

    test "a glob or a regex matching more than one host is unconvertible" do
      for pattern <- ["api-*.example.com", "*.*.internal", "^localhost.*$", "^api\\d+\\.x\\.com$"] do
        assert {:unconvertible, reason} = Upgrade.upgrade(pattern, []), pattern
        assert reason =~ "glob or a regular expression"
      end
    end
  end

  describe "upgrade/2, host conditions" do
    test "one naming a host moves into an any-host field" do
      assert Upgrade.upgrade("*", [host("equals", "API.example.com")]) ==
               {:ok, "api.example.com", []}

      assert Upgrade.upgrade(nil, %{"0" => host("wildcard", "*.example.com")}) ==
               {:ok, "*.example.com", %{}}

      assert Upgrade.upgrade(nil, [host("matches", "^a\\.example\\.com$")]) ==
               {:ok, "a.example.com", []}

      # `*` matched every host, so it narrows nothing.
      assert Upgrade.upgrade("a.com", [host("wildcard", "*")]) == {:ok, "a.com", []}
    end

    # A condition is lifted only as far as it matched, never widened: equals
    # compared hosts literally, and a value with a port matched no host.
    test "one that never matched a host is unconvertible, not widened" do
      for condition <- [
            host("equals", "*.example.com"),
            host("equals", "^.*$"),
            host("equals", "^a\\.example\\.com$"),
            host("equals", "a.example.com:443"),
            host("wildcard", "a.example.com:443"),
            host("matches", "^.*$"),
            host("wildcard", ".*")
          ] do
        assert {:unconvertible, reason} = Upgrade.upgrade("*", [condition]), inspect(condition)
        assert reason =~ "never matched a host"
      end
    end

    test "one nested in the field's host, or holding it, narrows the field to the inner one" do
      assert Upgrade.upgrade("*.example.com", [host("equals", "a.example.com")]) ==
               {:ok, "a.example.com", []}

      assert Upgrade.upgrade("a.example.com", [host("wildcard", "*.example.com")]) ==
               {:ok, "a.example.com", []}

      assert Upgrade.upgrade("*.example.com", [host("wildcard", "*.eu.example.com")]) ==
               {:ok, "*.eu.example.com", []}

      assert {:unconvertible, _reason} =
               Upgrade.upgrade("*.example.com", [host("equals", "example.com")])
    end

    test "one naming the field's own host is dropped" do
      assert Upgrade.upgrade("api.example.com", [host("equals", "API.example.com")]) ==
               {:ok, "api.example.com", []}
    end

    test "a disabled one is dropped, whatever it says" do
      disabled = Map.put(host("contains", "x"), "enabled", false)
      assert Upgrade.upgrade("a.com", [disabled]) == {:ok, "a.com", []}
    end

    test "the rest is unconvertible" do
      for condition <- [
            host("starts_with", "api-"),
            host("contains", "staging"),
            host("regex", "^api\\d+"),
            host("wildcard", "api-*.example.com"),
            Map.put(host("equals", "a.com"), "negate", true),
            host("equals", "{{HOST}}")
          ] do
        assert {:unconvertible, _reason} = Upgrade.upgrade("*", [condition]), inspect(condition)
      end

      assert {:unconvertible, reason} = Upgrade.upgrade("a.com", [host("equals", "b.com")])
      assert reason =~ "another host"
    end
  end

  test "current?/2 is true only for the restricted form" do
    assert Upgrade.current?("api.example.com", [])
    assert Upgrade.current?(nil, %{})
    refute Upgrade.current?("api.example.com:443", [])
    refute Upgrade.current?("^a\\.com$", [])
    refute Upgrade.current?("*", [host("equals", "a.com")])
  end
end
