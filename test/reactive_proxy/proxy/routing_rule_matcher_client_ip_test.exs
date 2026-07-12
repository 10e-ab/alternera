defmodule ReactiveProxy.Proxy.RoutingRuleMatcherClientIpTest do
  use ExUnit.Case, async: true
  alias ReactiveProxy.Proxy.RoutingRuleMatcher

  describe "client_ip condition matching" do
    test "matches exact IP address with equals operator" do
      rule = %{
        host_pattern: "example.com",
        conditions: [
          %{"type" => "client_ip", "value" => "192.168.1.100", "operator" => "equals"}
        ]
      }

      request_match = %{
        host: "example.com",
        client_ip: "192.168.1.100",
        path: "/test"
      }

      request_no_match = %{
        host: "example.com",
        client_ip: "192.168.1.101",
        path: "/test"
      }

      assert RoutingRuleMatcher.conditions_match?(rule, request_match)
      refute RoutingRuleMatcher.conditions_match?(rule, request_no_match)
    end

    test "matches IP address prefix with starts_with operator" do
      rule = %{
        host_pattern: "example.com",
        conditions: [
          %{"type" => "client_ip", "pattern" => "192.168.1.", "operator" => "starts_with"}
        ]
      }

      request_match = %{
        host: "example.com",
        client_ip: "192.168.1.100",
        path: "/test"
      }

      request_no_match = %{
        host: "example.com",
        client_ip: "10.0.0.1",
        path: "/test"
      }

      assert RoutingRuleMatcher.conditions_match?(rule, request_match)
      refute RoutingRuleMatcher.conditions_match?(rule, request_no_match)
    end

    test "matches IP address with contains operator" do
      rule = %{
        host_pattern: "example.com",
        conditions: [
          %{"type" => "client_ip", "pattern" => ".168.", "operator" => "contains"}
        ]
      }

      request_match = %{
        host: "example.com",
        client_ip: "192.168.1.100",
        path: "/test"
      }

      request_no_match = %{
        host: "example.com",
        client_ip: "10.0.0.1",
        path: "/test"
      }

      assert RoutingRuleMatcher.conditions_match?(rule, request_match)
      refute RoutingRuleMatcher.conditions_match?(rule, request_no_match)
    end

    test "matches IP address with regex operator" do
      rule = %{
        host_pattern: "example.com",
        conditions: [
          %{
            "type" => "client_ip",
            "pattern" => "^192\\.168\\.\\d+\\.\\d+$",
            "operator" => "regex"
          }
        ]
      }

      request_match = %{
        host: "example.com",
        client_ip: "192.168.1.100",
        path: "/test"
      }

      request_no_match = %{
        host: "example.com",
        client_ip: "10.0.0.1",
        path: "/test"
      }

      assert RoutingRuleMatcher.conditions_match?(rule, request_match)
      refute RoutingRuleMatcher.conditions_match?(rule, request_no_match)
    end

    test "matches IP address with in_list operator" do
      rule = %{
        host_pattern: "example.com",
        conditions: [
          %{
            "type" => "client_ip",
            "pattern" => "192.168.1.100, 192.168.1.101, 10.0.0.1",
            "operator" => "in_list"
          }
        ]
      }

      request_match_1 = %{
        host: "example.com",
        client_ip: "192.168.1.100",
        path: "/test"
      }

      request_match_2 = %{
        host: "example.com",
        client_ip: "10.0.0.1",
        path: "/test"
      }

      request_no_match = %{
        host: "example.com",
        client_ip: "172.16.0.1",
        path: "/test"
      }

      assert RoutingRuleMatcher.conditions_match?(rule, request_match_1)
      assert RoutingRuleMatcher.conditions_match?(rule, request_match_2)
      refute RoutingRuleMatcher.conditions_match?(rule, request_no_match)
    end

    test "handles missing client_ip in request" do
      rule = %{
        host_pattern: "example.com",
        conditions: [
          %{"type" => "client_ip", "value" => "192.168.1.100", "operator" => "equals"}
        ]
      }

      request = %{
        host: "example.com",
        path: "/test"
      }

      refute RoutingRuleMatcher.conditions_match?(rule, request)
    end

    test "defaults to equals operator when not specified" do
      rule = %{
        host_pattern: "example.com",
        conditions: [
          %{"type" => "client_ip", "value" => "192.168.1.100"}
        ]
      }

      request_match = %{
        host: "example.com",
        client_ip: "192.168.1.100",
        path: "/test"
      }

      request_no_match = %{
        host: "example.com",
        client_ip: "192.168.1.101",
        path: "/test"
      }

      assert RoutingRuleMatcher.conditions_match?(rule, request_match)
      refute RoutingRuleMatcher.conditions_match?(rule, request_no_match)
    end

    test "matches IPv6 address" do
      rule = %{
        host_pattern: "example.com",
        conditions: [
          %{"type" => "client_ip", "value" => "::1", "operator" => "equals"}
        ]
      }

      request_match = %{
        host: "example.com",
        client_ip: "::1",
        path: "/test"
      }

      request_no_match = %{
        host: "example.com",
        client_ip: "::2",
        path: "/test"
      }

      assert RoutingRuleMatcher.conditions_match?(rule, request_match)
      refute RoutingRuleMatcher.conditions_match?(rule, request_no_match)
    end

    test "combines client_ip condition with other conditions" do
      rule = %{
        host_pattern: "example.com",
        conditions: [
          %{"type" => "client_ip", "value" => "192.168.1.100", "operator" => "equals"},
          %{"type" => "path", "pattern" => "/api", "operator" => "starts_with"},
          %{"type" => "method", "value" => "GET"}
        ]
      }

      request_match = %{
        host: "example.com",
        client_ip: "192.168.1.100",
        path: "/api/test",
        method: "GET"
      }

      request_wrong_ip = %{
        host: "example.com",
        client_ip: "10.0.0.1",
        path: "/api/test",
        method: "GET"
      }

      request_wrong_path = %{
        host: "example.com",
        client_ip: "192.168.1.100",
        path: "/other",
        method: "GET"
      }

      assert RoutingRuleMatcher.conditions_match?(rule, request_match)
      refute RoutingRuleMatcher.conditions_match?(rule, request_wrong_ip)
      refute RoutingRuleMatcher.conditions_match?(rule, request_wrong_path)
    end
  end
end
