defmodule ReactiveProxy.Proxy.RoutingRuleMatcherPortTest do
  use ExUnit.Case, async: true
  alias ReactiveProxy.Proxy.HttpUtils
  alias ReactiveProxy.Proxy.RoutingRuleMatcher

  describe "host matching with ports" do
    test "matches HTTPS request without explicit port against rule with :443" do
      rule = %{
        host_pattern: "mule.local:443",
        name: "Test Rule with Port 443"
      }

      request = %{
        host: "mule.local",
        scheme: "https",
        headers: %{"Host" => "mule.local"},
        method: "GET",
        path: "/test"
      }

      # HTTPS defaults to port 443, so this should match
      assert RoutingRuleMatcher.host_matches?(rule, request)
    end

    test "matches HTTPS request with explicit :443 against rule with :443" do
      rule = %{
        host_pattern: "mule.local:443",
        name: "Test Rule with Port 443"
      }

      request = %{
        host: "mule.local",
        port: 443,
        scheme: "https",
        headers: %{"Host" => "mule.local:443"},
        method: "GET",
        path: "/test"
      }

      assert RoutingRuleMatcher.host_matches?(rule, request)
    end

    test "does not match HTTP request against rule with :443" do
      rule = %{
        host_pattern: "mule.local:443",
        name: "Test Rule with Port 443"
      }

      request = %{
        host: "mule.local",
        scheme: "http",
        headers: %{"Host" => "mule.local"},
        method: "GET",
        path: "/test"
      }

      # HTTP defaults to port 80, not 443
      refute RoutingRuleMatcher.host_matches?(rule, request)
    end

    test "matches any port when rule has no port specified" do
      rule = %{
        host_pattern: "mule.local",
        name: "Test Rule without Port"
      }

      request_https = %{
        host: "mule.local",
        scheme: "https",
        headers: %{"Host" => "mule.local"},
        method: "GET",
        path: "/test"
      }

      request_http = %{
        host: "mule.local",
        scheme: "http",
        headers: %{"Host" => "mule.local"},
        method: "GET",
        path: "/test"
      }

      # Both should match since rule doesn't specify port
      assert RoutingRuleMatcher.host_matches?(rule, request_https)
      assert RoutingRuleMatcher.host_matches?(rule, request_http)
    end

    test "wildcard pattern with port matches correctly" do
      rule = %{
        host_pattern: "*.local:443",
        name: "Wildcard Rule with Port"
      }

      request_match = %{
        host: "mule.local",
        scheme: "https",
        headers: %{"Host" => "mule.local"},
        method: "GET",
        path: "/test"
      }

      request_no_match = %{
        host: "mule.local",
        scheme: "http",
        headers: %{"Host" => "mule.local"},
        method: "GET",
        path: "/test"
      }

      assert RoutingRuleMatcher.host_matches?(rule, request_match)
      refute RoutingRuleMatcher.host_matches?(rule, request_no_match)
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
