defmodule AlterneraProxy.Pipelines.MatcherClientIpTest do
  use ExUnit.Case, async: true
  alias AlterneraProxy.Pipelines

  describe "client_ip condition matching" do
    test "matches exact IP address with equals operator" do
      pipeline = %{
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

      assert Pipelines.Matcher.conditions_match?(pipeline, request_match)
      refute Pipelines.Matcher.conditions_match?(pipeline, request_no_match)
    end

    test "matches IP address prefix with starts_with operator" do
      pipeline = %{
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

      assert Pipelines.Matcher.conditions_match?(pipeline, request_match)
      refute Pipelines.Matcher.conditions_match?(pipeline, request_no_match)
    end

    test "matches IP address with contains operator" do
      pipeline = %{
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

      assert Pipelines.Matcher.conditions_match?(pipeline, request_match)
      refute Pipelines.Matcher.conditions_match?(pipeline, request_no_match)
    end

    test "matches IP address with regex operator" do
      pipeline = %{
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

      assert Pipelines.Matcher.conditions_match?(pipeline, request_match)
      refute Pipelines.Matcher.conditions_match?(pipeline, request_no_match)
    end

    test "matches IP address with in_list operator" do
      pipeline = %{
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

      assert Pipelines.Matcher.conditions_match?(pipeline, request_match_1)
      assert Pipelines.Matcher.conditions_match?(pipeline, request_match_2)
      refute Pipelines.Matcher.conditions_match?(pipeline, request_no_match)
    end

    test "handles missing client_ip in request" do
      pipeline = %{
        host_pattern: "example.com",
        conditions: [
          %{"type" => "client_ip", "value" => "192.168.1.100", "operator" => "equals"}
        ]
      }

      request = %{
        host: "example.com",
        path: "/test"
      }

      refute Pipelines.Matcher.conditions_match?(pipeline, request)
    end

    test "defaults to equals operator when not specified" do
      pipeline = %{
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

      assert Pipelines.Matcher.conditions_match?(pipeline, request_match)
      refute Pipelines.Matcher.conditions_match?(pipeline, request_no_match)
    end

    test "matches IPv6 address" do
      pipeline = %{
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

      assert Pipelines.Matcher.conditions_match?(pipeline, request_match)
      refute Pipelines.Matcher.conditions_match?(pipeline, request_no_match)
    end

    test "combines client_ip condition with other conditions" do
      pipeline = %{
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

      assert Pipelines.Matcher.conditions_match?(pipeline, request_match)
      refute Pipelines.Matcher.conditions_match?(pipeline, request_wrong_ip)
      refute Pipelines.Matcher.conditions_match?(pipeline, request_wrong_path)
    end
  end
end
