defmodule ReactiveProxy.RoutingRules.MatcherTest do
  @moduledoc """
  Unit tests for the RoutingRuleMatcher module.
  Tests pattern matching, condition evaluation, and wildcard support.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.RoutingRuleMatcher

  describe "compile_pattern/1" do
    test "compiles exact match patterns" do
      regex = RoutingRuleMatcher.compile_pattern("example.com")
      assert Regex.match?(regex, "example.com")
      refute Regex.match?(regex, "sub.example.com")
      refute Regex.match?(regex, "example.net")
    end

    test "compiles wildcard patterns with *" do
      regex = RoutingRuleMatcher.compile_pattern("*.example.com")
      assert Regex.match?(regex, "api.example.com")
      assert Regex.match?(regex, "www.example.com")
      assert Regex.match?(regex, "sub.sub.example.com")
      refute Regex.match?(regex, "example.com")
    end

    test "compiles patterns with port wildcards" do
      regex = RoutingRuleMatcher.compile_pattern("localhost:808*")
      assert Regex.match?(regex, "localhost:8080")
      assert Regex.match?(regex, "localhost:8088")
      assert Regex.match?(regex, "localhost:8089")
      refute Regex.match?(regex, "localhost:8090")
    end

    test "compiles prefix wildcards" do
      regex = RoutingRuleMatcher.compile_pattern("api-*")
      assert Regex.match?(regex, "api-v1")
      assert Regex.match?(regex, "api-v2")
      assert Regex.match?(regex, "api-production")
      refute Regex.match?(regex, "web-api")
    end

    test "compiles multiple wildcard patterns" do
      regex = RoutingRuleMatcher.compile_pattern("*.*.example.com")
      assert Regex.match?(regex, "api.v1.example.com")
      assert Regex.match?(regex, "www.staging.example.com")
      refute Regex.match?(regex, "api.example.com")
    end

    test "handles special regex characters in patterns" do
      regex = RoutingRuleMatcher.compile_pattern("example.com?query=test")
      # ? is a special regex character, should be escaped
      refute Regex.match?(regex, "exampleXcom?query=test")
      assert Regex.match?(regex, "example.com?query=test")
    end
  end

  describe "matches?/2" do
    test "matches request with host pattern only" do
      rule = %{
        host_pattern: "api.example.com",
        compiled_pattern: RoutingRuleMatcher.compile_pattern("api.example.com"),
        conditions: []
      }

      request = %{
        host: "api.example.com",
        method: "GET",
        path: "/users"
      }

      assert RoutingRuleMatcher.matches?(rule, request)
    end

    test "matches request with wildcard host pattern" do
      rule = %{
        host_pattern: "*.example.com",
        compiled_pattern: RoutingRuleMatcher.compile_pattern("*.example.com"),
        conditions: []
      }

      assert RoutingRuleMatcher.matches?(rule, %{host: "api.example.com"})
      assert RoutingRuleMatcher.matches?(rule, %{host: "www.example.com"})
      refute RoutingRuleMatcher.matches?(rule, %{host: "example.com"})
    end

    test "matches request with path condition" do
      rule = %{
        host_pattern: "example.com",
        compiled_pattern: RoutingRuleMatcher.compile_pattern("example.com"),
        conditions: [
          %{"type" => "path", "pattern" => "/api/*", "comparison" => "matches"}
        ]
      }

      request = %{host: "example.com", path: "/api/users"}
      assert RoutingRuleMatcher.matches?(rule, request)

      request = %{host: "example.com", path: "/web/users"}
      refute RoutingRuleMatcher.matches?(rule, request)
    end

    test "matches request with method condition" do
      rule = %{
        host_pattern: "example.com",
        compiled_pattern: RoutingRuleMatcher.compile_pattern("example.com"),
        conditions: [
          %{"type" => "method", "value" => "POST", "comparison" => "equals"}
        ]
      }

      request = %{host: "example.com", method: "POST"}
      assert RoutingRuleMatcher.matches?(rule, request)

      request = %{host: "example.com", method: "GET"}
      refute RoutingRuleMatcher.matches?(rule, request)
    end

    test "matches request with protocol condition" do
      rule = %{
        host_pattern: "example.com",
        compiled_pattern: RoutingRuleMatcher.compile_pattern("example.com"),
        conditions: [
          %{"type" => "protocol", "value" => "https", "comparison" => "equals"}
        ]
      }

      request = %{host: "example.com", url: "https://example.com/test"}
      assert RoutingRuleMatcher.matches?(rule, request)

      request = %{host: "example.com", url: "http://example.com/test"}
      refute RoutingRuleMatcher.matches?(rule, request)
    end

    test "matches request with header condition" do
      rule = %{
        host_pattern: "example.com",
        compiled_pattern: RoutingRuleMatcher.compile_pattern("example.com"),
        conditions: [
          %{
            "type" => "headers",
            "pattern" => "X-Custom-*",
            "value" => "test",
            "comparison" => "equals"
          }
        ]
      }

      request = %{
        host: "example.com",
        headers: %{"X-Custom-Header" => "test"}
      }

      assert RoutingRuleMatcher.matches?(rule, request)

      request = %{
        host: "example.com",
        headers: %{"X-Custom-Header" => "wrong"}
      }

      refute RoutingRuleMatcher.matches?(rule, request)
    end

    test "matches request with query parameter condition" do
      rule = %{
        host_pattern: "example.com",
        compiled_pattern: RoutingRuleMatcher.compile_pattern("example.com"),
        conditions: [
          %{
            "type" => "query",
            "pattern" => "api_key",
            "comparison" => "exists"
          }
        ]
      }

      request = %{
        host: "example.com",
        query_string: "api_key=secret&user=test"
      }

      assert RoutingRuleMatcher.matches?(rule, request)

      request = %{
        host: "example.com",
        query_string: "user=test"
      }

      refute RoutingRuleMatcher.matches?(rule, request)
    end

    test "matches request with multiple conditions (AND logic)" do
      rule = %{
        host_pattern: "example.com",
        compiled_pattern: RoutingRuleMatcher.compile_pattern("example.com"),
        conditions: [
          %{"type" => "method", "value" => "POST", "comparison" => "equals"},
          %{"type" => "path", "pattern" => "/api/*", "comparison" => "matches"}
        ]
      }

      # Both conditions match
      request = %{
        host: "example.com",
        method: "POST",
        path: "/api/users"
      }

      assert RoutingRuleMatcher.matches?(rule, request)

      # Only one condition matches
      request = %{
        host: "example.com",
        method: "GET",
        path: "/api/users"
      }

      refute RoutingRuleMatcher.matches?(rule, request)
    end

    test "does not match when host pattern doesn't match" do
      rule = %{
        host_pattern: "example.com",
        compiled_pattern: RoutingRuleMatcher.compile_pattern("example.com"),
        conditions: []
      }

      request = %{host: "different.com"}
      refute RoutingRuleMatcher.matches?(rule, request)
    end

    test "handles nil conditions gracefully" do
      rule = %{
        host_pattern: "example.com",
        compiled_pattern: RoutingRuleMatcher.compile_pattern("example.com"),
        conditions: nil
      }

      request = %{host: "example.com"}
      assert RoutingRuleMatcher.matches?(rule, request)
    end

    test "handles missing request fields gracefully" do
      rule = %{
        host_pattern: "example.com",
        compiled_pattern: RoutingRuleMatcher.compile_pattern("example.com"),
        conditions: [
          %{"type" => "headers", "pattern" => "X-Test", "comparison" => "exists"}
        ]
      }

      # Request without headers field
      request = %{host: "example.com"}
      refute RoutingRuleMatcher.matches?(rule, request)
    end
  end
end
