defmodule AlterneraProxy.Testing.TestMatcherClientIpTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.TestMatcher

  describe "evaluate_condition client_ip matching" do
    test "matches exact IP address with equals operator" do
      condition = %{
        "type" => "client_ip",
        "value" => "192.168.1.100",
        "operator" => "equals"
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

      assert {:match, _details} =
               TestMatcher.evaluate_condition_with_details(condition, request_match)

      assert {:no_match, _} =
               TestMatcher.evaluate_condition_with_details(condition, request_no_match)
    end

    test "matches IP address prefix with starts_with operator" do
      condition = %{
        "type" => "client_ip",
        "pattern" => "192.168.1.",
        "operator" => "starts_with"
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

      assert {:match, _details} =
               TestMatcher.evaluate_condition_with_details(condition, request_match)

      assert {:no_match, _} =
               TestMatcher.evaluate_condition_with_details(condition, request_no_match)
    end

    test "matches IP address with contains operator" do
      condition = %{
        "type" => "client_ip",
        "pattern" => ".168.",
        "operator" => "contains"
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

      assert {:match, _details} =
               TestMatcher.evaluate_condition_with_details(condition, request_match)

      assert {:no_match, _} =
               TestMatcher.evaluate_condition_with_details(condition, request_no_match)
    end

    test "matches IP address with regex operator" do
      condition = %{
        "type" => "client_ip",
        "pattern" => "^192\\.168\\.\\d+\\.\\d+$",
        "operator" => "regex"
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

      assert {:match, _details} =
               TestMatcher.evaluate_condition_with_details(condition, request_match)

      assert {:no_match, _} =
               TestMatcher.evaluate_condition_with_details(condition, request_no_match)
    end

    test "matches IP address with wildcard operator" do
      condition = %{
        "type" => "client_ip",
        "pattern" => "192.168.*.*",
        "operator" => "wildcard"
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

      assert {:match, _details} =
               TestMatcher.evaluate_condition_with_details(condition, request_match)

      assert {:no_match, _} =
               TestMatcher.evaluate_condition_with_details(condition, request_no_match)
    end

    test "matches IP address with in_list operator" do
      condition = %{
        "type" => "client_ip",
        "pattern" => "192.168.1.100, 192.168.1.101, 10.0.0.1",
        "operator" => "in_list"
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

      assert {:match, _} = TestMatcher.evaluate_condition_with_details(condition, request_match_1)
      assert {:match, _} = TestMatcher.evaluate_condition_with_details(condition, request_match_2)

      assert {:no_match, _} =
               TestMatcher.evaluate_condition_with_details(condition, request_no_match)
    end

    test "handles missing client_ip in request" do
      condition = %{
        "type" => "client_ip",
        "value" => "192.168.1.100",
        "operator" => "equals"
      }

      request = %{
        host: "example.com",
        path: "/test"
      }

      assert {:no_match, _} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "defaults to equals operator when not specified" do
      condition = %{
        "type" => "client_ip",
        "value" => "192.168.1.100"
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

      assert {:match, _} = TestMatcher.evaluate_condition_with_details(condition, request_match)

      assert {:no_match, _} =
               TestMatcher.evaluate_condition_with_details(condition, request_no_match)
    end

    test "matches IPv6 address" do
      condition = %{
        "type" => "client_ip",
        "value" => "::1",
        "operator" => "equals"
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

      assert {:match, _} = TestMatcher.evaluate_condition_with_details(condition, request_match)

      assert {:no_match, _} =
               TestMatcher.evaluate_condition_with_details(condition, request_no_match)
    end

    test "returns correct match details" do
      condition = %{
        "type" => "client_ip",
        "pattern" => "192.168.1.100",
        "operator" => "equals"
      }

      request = %{
        host: "example.com",
        client_ip: "192.168.1.100",
        path: "/test"
      }

      assert {:match, details} = TestMatcher.evaluate_condition_with_details(condition, request)
      assert details.client_ip.pattern == "192.168.1.100"
      assert details.client_ip.actual == "192.168.1.100"
      assert details.client_ip.operator == "equals"
    end

    test "returns correct no_match details" do
      condition = %{
        "type" => "client_ip",
        "value" => "192.168.1.100",
        "operator" => "equals"
      }

      request = %{
        host: "example.com",
        client_ip: "10.0.0.1",
        path: "/test"
      }

      assert {:no_match, details} =
               TestMatcher.evaluate_condition_with_details(condition, request)

      assert details[:type] == "client_ip"
      assert details[:expected] == "192.168.1.100"
      assert details[:actual] == "10.0.0.1"
    end
  end

  describe "matches?/2 with client_ip condition" do
    test "test matches when client_ip condition is satisfied" do
      test = %{
        id: Ecto.UUID.generate(),
        conditions: %{
          "0" => %{
            "type" => "client_ip",
            "value" => "192.168.1.100",
            "operator" => "equals",
            "enabled" => true
          }
        }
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

      assert TestMatcher.matches?(test, request_match)
      refute TestMatcher.matches?(test, request_no_match)
    end

    test "test combines client_ip with other conditions" do
      test = %{
        id: Ecto.UUID.generate(),
        conditions: %{
          "0" => %{
            "type" => "client_ip",
            "pattern" => "192.168.",
            "operator" => "starts_with",
            "enabled" => true
          },
          "1" => %{
            "type" => "method",
            "value" => "GET",
            "enabled" => true
          }
        }
      }

      request_match = %{
        host: "example.com",
        client_ip: "192.168.1.100",
        method: "GET",
        path: "/test"
      }

      request_wrong_ip = %{
        host: "example.com",
        client_ip: "10.0.0.1",
        method: "GET",
        path: "/test"
      }

      request_wrong_method = %{
        host: "example.com",
        client_ip: "192.168.1.100",
        method: "POST",
        path: "/test"
      }

      assert TestMatcher.matches?(test, request_match)
      refute TestMatcher.matches?(test, request_wrong_ip)
      refute TestMatcher.matches?(test, request_wrong_method)
    end

    test "disabled client_ip condition is ignored" do
      test = %{
        id: Ecto.UUID.generate(),
        conditions: %{
          "0" => %{
            "type" => "client_ip",
            "value" => "192.168.1.100",
            "operator" => "equals",
            "enabled" => false
          },
          "1" => %{
            "type" => "method",
            "value" => "GET",
            "enabled" => true
          }
        }
      }

      # Should match because client_ip condition is disabled
      request = %{
        host: "example.com",
        client_ip: "10.0.0.1",
        method: "GET",
        path: "/test"
      }

      assert TestMatcher.matches?(test, request)
    end
  end
end
