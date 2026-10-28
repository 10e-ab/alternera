defmodule AlterneraProxy.Pipelines.MatcherTest do
  @moduledoc """
  Unit tests for the Pipelines.Matcher module.
  Tests pattern matching, condition evaluation, and wildcard support.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines

  describe "compile_pattern/1" do
    test "compiles exact match patterns" do
      regex = Pipelines.Matcher.compile_pattern("example.com")
      assert Regex.match?(regex, "example.com")
      refute Regex.match?(regex, "sub.example.com")
      refute Regex.match?(regex, "example.net")
    end

    test "compiles wildcard patterns with *" do
      regex = Pipelines.Matcher.compile_pattern("*.example.com")
      assert Regex.match?(regex, "api.example.com")
      assert Regex.match?(regex, "www.example.com")
      assert Regex.match?(regex, "sub.sub.example.com")
      refute Regex.match?(regex, "example.com")
    end

    # A port is digits after the host; a glob in the port never matched a
    # request host (the host is compared without its port) and is refused.
    test "refuses a wildcard in the port" do
      assert Pipelines.Matcher.compile_pattern("localhost:808*") == nil
      assert {:error, :syntax} = Pipelines.Matcher.parse_host_pattern("localhost:808*")
    end

    # A pipeline's host names no port (a Port condition matches it), so a
    # stored `host:port` matches nothing.
    test "a pattern with a port is unsupported" do
      assert Pipelines.Matcher.compile_pattern("localhost:8080") == nil
      assert {:error, :unsupported} = Pipelines.Matcher.parse_host_pattern("localhost:8080")
    end

    # Globs and regular expressions are not a pipeline host; a stored one
    # matches nothing.
    test "a glob is unsupported" do
      for pattern <- ["api-*", "*.*.example.com", "^api\\d+\\.example\\.com$"] do
        assert Pipelines.Matcher.compile_pattern(pattern) == nil, pattern
        assert {:error, :unsupported} = Pipelines.Matcher.parse_host_pattern(pattern)
      end
    end

    test "escapes the dots of an exact host" do
      regex = Pipelines.Matcher.compile_pattern("example.com")
      refute Regex.match?(regex, "exampleXcom")
    end

    test "refuses characters no host has" do
      assert Pipelines.Matcher.compile_pattern("example.com?query=test") == nil
      assert Pipelines.Matcher.compile_pattern("example\\.com") == nil
    end
  end

  describe "matches?/2" do
    test "matches request with host pattern only" do
      pipeline = %{
        host_pattern: "api.example.com",
        compiled_pattern: Pipelines.Matcher.compile_pattern("api.example.com"),
        conditions: []
      }

      request = %{
        host: "api.example.com",
        method: "GET",
        path: "/users"
      }

      assert Pipelines.Matcher.matches?(pipeline, request)
    end

    test "matches request with wildcard host pattern" do
      pipeline = %{
        host_pattern: "*.example.com",
        compiled_pattern: Pipelines.Matcher.compile_pattern("*.example.com"),
        conditions: []
      }

      assert Pipelines.Matcher.matches?(pipeline, %{host: "api.example.com"})
      assert Pipelines.Matcher.matches?(pipeline, %{host: "www.example.com"})
      refute Pipelines.Matcher.matches?(pipeline, %{host: "example.com"})
    end

    test "matches request with path condition" do
      pipeline = %{
        host_pattern: "example.com",
        compiled_pattern: Pipelines.Matcher.compile_pattern("example.com"),
        conditions: [
          %{"type" => "path", "pattern" => "/api/*", "operator" => "matches"}
        ]
      }

      request = %{host: "example.com", path: "/api/users"}
      assert Pipelines.Matcher.matches?(pipeline, request)

      request = %{host: "example.com", path: "/web/users"}
      refute Pipelines.Matcher.matches?(pipeline, request)
    end

    test "matches request with method condition" do
      pipeline = %{
        host_pattern: "example.com",
        compiled_pattern: Pipelines.Matcher.compile_pattern("example.com"),
        conditions: [
          %{"type" => "method", "value" => "POST", "operator" => "equals"}
        ]
      }

      request = %{host: "example.com", method: "POST"}
      assert Pipelines.Matcher.matches?(pipeline, request)

      request = %{host: "example.com", method: "GET"}
      refute Pipelines.Matcher.matches?(pipeline, request)
    end

    test "matches request with protocol condition" do
      pipeline = %{
        host_pattern: "example.com",
        compiled_pattern: Pipelines.Matcher.compile_pattern("example.com"),
        conditions: [
          %{"type" => "protocol", "value" => "https", "operator" => "equals"}
        ]
      }

      request = %{host: "example.com", url: "https://example.com/test"}
      assert Pipelines.Matcher.matches?(pipeline, request)

      request = %{host: "example.com", url: "http://example.com/test"}
      refute Pipelines.Matcher.matches?(pipeline, request)
    end

    test "matches request with header condition" do
      pipeline = %{
        host_pattern: "example.com",
        compiled_pattern: Pipelines.Matcher.compile_pattern("example.com"),
        conditions: [
          %{
            "type" => "headers",
            "pattern" => "X-Custom-*",
            "value" => "test",
            "operator" => "equals"
          }
        ]
      }

      request = %{
        host: "example.com",
        headers: %{"X-Custom-Header" => "test"}
      }

      assert Pipelines.Matcher.matches?(pipeline, request)

      request = %{
        host: "example.com",
        headers: %{"X-Custom-Header" => "wrong"}
      }

      refute Pipelines.Matcher.matches?(pipeline, request)
    end

    test "matches request with query parameter condition" do
      pipeline = %{
        host_pattern: "example.com",
        compiled_pattern: Pipelines.Matcher.compile_pattern("example.com"),
        conditions: [
          %{
            "type" => "query",
            "pattern" => "api_key",
            "operator" => "exists"
          }
        ]
      }

      request = %{
        host: "example.com",
        query_string: "api_key=secret&user=test"
      }

      assert Pipelines.Matcher.matches?(pipeline, request)

      request = %{
        host: "example.com",
        query_string: "user=test"
      }

      refute Pipelines.Matcher.matches?(pipeline, request)
    end

    test "matches request with multiple conditions (AND logic)" do
      pipeline = %{
        host_pattern: "example.com",
        compiled_pattern: Pipelines.Matcher.compile_pattern("example.com"),
        conditions: [
          %{"type" => "method", "value" => "POST", "operator" => "equals"},
          %{"type" => "path", "pattern" => "/api/*", "operator" => "matches"}
        ]
      }

      # Both conditions match
      request = %{
        host: "example.com",
        method: "POST",
        path: "/api/users"
      }

      assert Pipelines.Matcher.matches?(pipeline, request)

      # Only one condition matches
      request = %{
        host: "example.com",
        method: "GET",
        path: "/api/users"
      }

      refute Pipelines.Matcher.matches?(pipeline, request)
    end

    test "does not match when host pattern doesn't match" do
      pipeline = %{
        host_pattern: "example.com",
        compiled_pattern: Pipelines.Matcher.compile_pattern("example.com"),
        conditions: []
      }

      request = %{host: "different.com"}
      refute Pipelines.Matcher.matches?(pipeline, request)
    end

    test "handles nil conditions gracefully" do
      pipeline = %{
        host_pattern: "example.com",
        compiled_pattern: Pipelines.Matcher.compile_pattern("example.com"),
        conditions: nil
      }

      request = %{host: "example.com"}
      assert Pipelines.Matcher.matches?(pipeline, request)
    end

    test "handles missing request fields gracefully" do
      pipeline = %{
        host_pattern: "example.com",
        compiled_pattern: Pipelines.Matcher.compile_pattern("example.com"),
        conditions: [
          %{"type" => "headers", "pattern" => "X-Test", "operator" => "exists"}
        ]
      }

      # Request without headers field
      request = %{host: "example.com"}
      refute Pipelines.Matcher.matches?(pipeline, request)
    end
  end
end
