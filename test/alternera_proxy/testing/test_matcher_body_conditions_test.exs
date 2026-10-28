defmodule AlterneraProxy.Testing.TestMatcherBodyConditionsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.TestMatcher

  describe "request_body condition" do
    test "matches body with contains operator" do
      condition = %{
        "type" => "request_body",
        "operator" => "contains",
        "value" => "user_action"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"action": "user_action", "user_id": 123})
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "does not match body when substring not found" do
      condition = %{
        "type" => "request_body",
        "operator" => "contains",
        "value" => "admin_action"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"action": "user_action", "user_id": 123})
      }

      refute TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "matches body with equals operator" do
      condition = %{
        "type" => "request_body",
        "operator" => "equals",
        "value" => ~s({"exact":"match"})
      }

      request = %{
        method: "POST",
        path: "/api/data",
        body: ~s({"exact":"match"})
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "matches body with regex operator" do
      condition = %{
        "type" => "request_body",
        "operator" => "regex",
        "value" => "user_\\d+"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"user_id": "user_123"})
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "handles empty body gracefully" do
      condition = %{
        "type" => "request_body",
        "operator" => "contains",
        "value" => "something"
      }

      request = %{
        method: "GET",
        path: "/api/users"
      }

      refute TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "handles binary body (iodata)" do
      condition = %{
        "type" => "request_body",
        "operator" => "contains",
        "value" => "test"
      }

      request = %{
        method: "POST",
        path: "/api/data",
        body: ["test", " data"]
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end
  end

  describe "request_body_json condition" do
    test "matches JSON path with expected value" do
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.user.role",
        "expected_value" => "admin"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"user": {"role": "admin", "name": "John"}})
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "does not match when JSON path value differs" do
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.user.role",
        "expected_value" => "admin"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"user": {"role": "user", "name": "John"}})
      }

      refute TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "matches JSON path existence (no expected value)" do
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.user.email"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"user": {"email": "test@example.com"}})
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "does not match when JSON path does not exist" do
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.user.phone"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"user": {"email": "test@example.com"}})
      }

      refute TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "matches nested JSON path" do
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.data.user.profile.type",
        "expected_value" => "premium"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"data": {"user": {"profile": {"type": "premium"}}}})
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "matches array element in JSON path" do
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.items[0].name",
        "expected_value" => "Product A"
      }

      request = %{
        method: "POST",
        path: "/api/cart",
        body: ~s({"items": [{"name": "Product A", "price": 10}]})
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "handles invalid JSON gracefully" do
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.user.role",
        "expected_value" => "admin"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s(invalid json {)
      }

      refute TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "handles empty body gracefully for JSON path" do
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.user.role",
        "expected_value" => "admin"
      }

      request = %{
        method: "POST",
        path: "/api/users"
      }

      refute TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "performs case-insensitive string comparison" do
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.action",
        "expected_value" => "CREATE"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"action": "create"})
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "compares numeric values" do
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.count",
        "expected_value" => "5"
      }

      request = %{
        method: "POST",
        path: "/api/data",
        body: ~s({"count": 5})
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end
  end

  describe "combined conditions with body matching" do
    test "matches when both path and body conditions match" do
      conditions = %{
        "1" => %{
          "type" => "path",
          "operator" => "equals",
          "pattern" => "/api/users"
        },
        "2" => %{
          "type" => "request_body",
          "operator" => "contains",
          "value" => "admin"
        }
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"role": "admin"})
      }

      assert TestMatcher.matches?(%{conditions: conditions}, request)
    end

    test "does not match when body condition fails" do
      conditions = %{
        "1" => %{
          "type" => "path",
          "operator" => "equals",
          "pattern" => "/api/users"
        },
        "2" => %{
          "type" => "request_body",
          "operator" => "contains",
          "value" => "admin"
        }
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s({"role": "user"})
      }

      refute TestMatcher.matches?(%{conditions: conditions}, request)
    end

    test "matches complex multi-condition test" do
      conditions = %{
        "1" => %{
          "type" => "method",
          "value" => "POST"
        },
        "2" => %{
          "type" => "path",
          "operator" => "starts_with",
          "pattern" => "/api/"
        },
        "3" => %{
          "type" => "request_body_json",
          "operator" => "json_path",
          "json_path" => "$.user.role",
          "expected_value" => "admin"
        }
      }

      request = %{
        method: "POST",
        path: "/api/users/create",
        body: ~s({"user": {"role": "admin", "name": "John"}})
      }

      assert TestMatcher.matches?(%{conditions: conditions}, request)
    end
  end
end
