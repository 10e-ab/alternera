defmodule AlterneraProxy.Pipelines.MatcherPortTest do
  use ExUnit.Case, async: true
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.HttpUtils

  # The port is matched by a Port condition; the Host field names the host
  # alone, and a stored `host:port` matches nothing.
  defp port(value), do: %{"type" => "port", "operator" => "equals", "value" => value}

  describe "host matching with ports" do
    test "matches HTTPS request without explicit port against a Port condition of 443" do
      pipeline = %{
        host_pattern: "erp.local",
        conditions: [port(443)],
        name: "Test Pipeline with Port 443"
      }

      request = %{
        host: "erp.local",
        scheme: "https",
        headers: %{"Host" => "erp.local"},
        method: "GET",
        path: "/test"
      }

      # HTTPS defaults to port 443, so this should match
      assert Pipelines.Matcher.matches?(pipeline, request)
    end

    test "matches HTTPS request with explicit :443 against a Port condition of 443" do
      pipeline = %{
        host_pattern: "erp.local",
        conditions: [port(443)],
        name: "Test Pipeline with Port 443"
      }

      request = %{
        host: "erp.local",
        port: 443,
        scheme: "https",
        headers: %{"Host" => "erp.local:443"},
        method: "GET",
        path: "/test"
      }

      assert Pipelines.Matcher.matches?(pipeline, request)
    end

    test "does not match HTTP request against a Port condition of 443" do
      pipeline = %{
        host_pattern: "erp.local",
        conditions: [port(443)],
        name: "Test Pipeline with Port 443"
      }

      request = %{
        host: "erp.local",
        scheme: "http",
        headers: %{"Host" => "erp.local"},
        method: "GET",
        path: "/test"
      }

      # HTTP defaults to port 80, not 443
      refute Pipelines.Matcher.matches?(pipeline, request)
    end

    test "a host pattern with a port matches nothing" do
      request = %{
        host: "erp.local",
        port: 443,
        scheme: "https",
        headers: %{"Host" => "erp.local"},
        method: "GET",
        path: "/test"
      }

      for pattern <- ["erp.local:443", "*.local:443"] do
        refute Pipelines.Matcher.host_matches?(%{host_pattern: pattern}, request), pattern
      end
    end

    test "matches any port when pipeline has no port specified" do
      pipeline = %{
        host_pattern: "erp.local",
        name: "Test Pipeline without Port"
      }

      request_https = %{
        host: "erp.local",
        scheme: "https",
        headers: %{"Host" => "erp.local"},
        method: "GET",
        path: "/test"
      }

      request_http = %{
        host: "erp.local",
        scheme: "http",
        headers: %{"Host" => "erp.local"},
        method: "GET",
        path: "/test"
      }

      # Both should match since pipeline doesn't specify port
      assert Pipelines.Matcher.host_matches?(pipeline, request_https)
      assert Pipelines.Matcher.host_matches?(pipeline, request_http)
    end

    test "a suffix host with a Port condition matches correctly" do
      pipeline = %{
        host_pattern: "*.local",
        conditions: [port(443)],
        name: "Wildcard Pipeline with Port"
      }

      request_match = %{
        host: "erp.local",
        scheme: "https",
        headers: %{"Host" => "erp.local"},
        method: "GET",
        path: "/test"
      }

      request_no_match = %{
        host: "erp.local",
        scheme: "http",
        headers: %{"Host" => "erp.local"},
        method: "GET",
        path: "/test"
      }

      assert Pipelines.Matcher.matches?(pipeline, request_match)
      refute Pipelines.Matcher.matches?(pipeline, request_no_match)
    end

    test "extract_port_from_request returns correct defaults" do
      https_request = %{
        scheme: "https",
        headers: %{"Host" => "example.com"}
      }

      http_request = %{
        scheme: "http",
        headers: %{"Host" => "example.com"}
      }

      assert HttpUtils.extract_port_from_request(https_request) == 443
      assert HttpUtils.extract_port_from_request(http_request) == 80
    end

    test "extract_port_from_request handles explicit ports" do
      request_with_port = %{
        port: 8080,
        scheme: "https",
        headers: %{"Host" => "example.com"}
      }

      request_with_host_port = %{
        scheme: "https",
        headers: %{"Host" => "example.com:9000"}
      }

      assert HttpUtils.extract_port_from_request(request_with_port) == 8080
      assert HttpUtils.extract_port_from_request(request_with_host_port) == 9000
    end
  end
end
