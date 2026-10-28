defmodule AlterneraProxy.Testing.TestMatcherConditionDetailsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.TestMatcher

  describe "evaluate_condition_with_details/2 - XML conditions" do
    test "returns match details for matching XPath with text value" do
      condition = %{
        "type" => "request_body_xml",
        "operator" => "xpath",
        "xpath" => "//user/@role",
        "expected_value" => "admin"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s(<user role="admin"><name>John</name></user>)
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "returns mismatch details with actual value for non-matching XPath" do
      condition = %{
        "type" => "request_body_xml",
        "operator" => "xpath",
        "xpath" => "//user/@role",
        "expected_value" => "admin"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s(<user role="user"><name>John</name></user>)
      }

      assert {:no_match, details} =
               TestMatcher.evaluate_condition_with_details(condition, request)

      assert details[:type] == "xml"
      assert details[:expected] == "admin"
      assert details[:actual] == "user"
    end

    test "matches XML structure when expected_value is serialized XML" do
      # This tests the smart XML comparison - when expected_value contains full XML,
      # we serialize the matched element and compare structures
      condition = %{
        "type" => "request_body_xml",
        "operator" => "xpath",
        "xpath" => "/*",
        "expected_value" => "<?xml version=\"1.0\"?><user role=\"admin\"><name>John</name></user>"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s(<user role="admin"><name>John</name></user>)
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "returns mismatch when XML structures differ" do
      condition = %{
        "type" => "request_body_xml",
        "operator" => "xpath",
        "xpath" => "/*",
        "expected_value" =>
          "<?xml version=\"1.0\"?>\n<user role=\"admin\"><name>Jane</name></user>"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s(<user role="admin"><name>John</name></user>)
      }

      assert {:no_match, details} =
               TestMatcher.evaluate_condition_with_details(condition, request)

      assert details[:type] == "xml"
      # Actual should contain the serialized element
      assert details[:actual] =~ ~r/<user role="admin"><name>John<\/name><\/user>/
    end
  end

  describe "evaluate_condition_with_details/2 - JSON conditions" do
    test "returns match details for matching JSONPath" do
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.user.role",
        "expected_value" => "admin"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: Jason.encode!(%{"user" => %{"role" => "admin", "name" => "John"}})
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "returns mismatch details with actual value for non-matching JSONPath" do
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.user.role",
        "expected_value" => "admin"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: Jason.encode!(%{"user" => %{"role" => "user", "name" => "John"}})
      }

      assert {:no_match, details} =
               TestMatcher.evaluate_condition_with_details(condition, request)

      assert details[:type] == "json"
      assert details[:expected] == "admin"
      assert details[:actual] == "user"
    end

    test "matches JSON structure when expected_value is JSON string" do
      # This tests smart JSON comparison - when expected_value is a JSON string
      # and actual is a structure, we parse and compare structures
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.user",
        "expected_value" => ~s({"role":"admin","name":"John"})
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: Jason.encode!(%{"user" => %{"role" => "admin", "name" => "John"}})
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "returns mismatch when JSON structures differ" do
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.user",
        "expected_value" => ~s({"role":"admin","name":"Jane"})
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: Jason.encode!(%{"user" => %{"role" => "admin", "name" => "John"}})
      }

      assert {:no_match, details} =
               TestMatcher.evaluate_condition_with_details(condition, request)

      assert details[:type] == "json"
      # Actual should contain the serialized structure
      assert details[:actual] =~ ~r/"name":"John"/
    end

    test "matches complex JSON arrays" do
      condition = %{
        "type" => "request_body_json",
        "operator" => "json_path",
        "json_path" => "$.users[0].role",
        "expected_value" => "admin"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: Jason.encode!(%{"users" => [%{"role" => "admin", "name" => "John"}]})
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end
  end

  describe "evaluate_condition_with_details/2 - URL conditions" do
    test "returns match details for matching URL" do
      condition = %{
        "type" => "url",
        "operator" => "equals",
        "pattern" => "https://api.example.com/v1/users"
      }

      request = %{
        method: "GET",
        path: "/v1/users",
        host: "api.example.com",
        scheme: "https",
        protocol: "https",
        query_params: %{}
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "returns mismatch details with actual URL for non-matching URL" do
      condition = %{
        "type" => "url",
        "operator" => "equals",
        "pattern" => "https://api.example.com/v1/users"
      }

      request = %{
        method: "GET",
        path: "/v1/posts",
        host: "api.example.com",
        scheme: "https",
        protocol: "https",
        query_params: %{}
      }

      assert {:no_match, details} =
               TestMatcher.evaluate_condition_with_details(condition, request)

      assert details[:type] == "url"
      assert details[:expected] == "https://api.example.com/v1/users"
      assert details[:actual] == "https://api.example.com/v1/posts"
    end

    test "builds URL from request components including query params" do
      condition = %{
        "type" => "url",
        "operator" => "equals",
        "pattern" => "https://api.example.com/v1/users?role=admin&status=active"
      }

      request = %{
        method: "GET",
        path: "/v1/users",
        host: "api.example.com",
        scheme: "https",
        protocol: "https",
        query_string: "role=admin&status=active"
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "respects equals_without_query operator" do
      condition = %{
        "type" => "url",
        "operator" => "equals_without_query",
        "pattern" => "https://api.example.com/v1/users"
      }

      request = %{
        method: "GET",
        path: "/v1/users",
        host: "api.example.com",
        scheme: "https",
        protocol: "https",
        query_params: %{"role" => "admin", "status" => "active"}
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "normalizes default HTTPS port (443)" do
      condition = %{
        "type" => "url",
        "operator" => "equals",
        "pattern" => "https://api.example.com/v1/users"
      }

      request = %{
        method: "GET",
        path: "/v1/users",
        host: "api.example.com",
        scheme: "https",
        protocol: "https",
        port: 443,
        query_params: %{}
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "includes non-default port in URL" do
      condition = %{
        "type" => "url",
        "operator" => "equals",
        "pattern" => "https://api.example.com:8443/v1/users"
      }

      request = %{
        method: "GET",
        path: "/v1/users",
        host: "api.example.com",
        scheme: "https",
        protocol: "https",
        port: 8443,
        query_params: %{}
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end
  end

  describe "evaluate_condition_with_details/2 - Port conditions" do
    test "returns match details for matching port" do
      condition = %{
        "type" => "port",
        "operator" => "equals",
        "value" => "8080"
      }

      request = %{
        method: "GET",
        path: "/",
        port: 8080
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "returns mismatch details with actual port for non-matching port" do
      condition = %{
        "type" => "port",
        "operator" => "equals",
        "value" => "8080"
      }

      request = %{
        method: "GET",
        path: "/",
        port: 443
      }

      assert {:no_match, details} =
               TestMatcher.evaluate_condition_with_details(condition, request)

      assert details[:type] == "port"
      assert details[:expected] == "8080"
      assert details[:actual] == 443
    end

    test "returns no_match (without raising) for a non-numeric port value" do
      condition = %{
        "type" => "port",
        "operator" => "equals",
        "value" => "not-a-port"
      }

      request = %{
        method: "GET",
        path: "/",
        port: 8080
      }

      assert {:no_match, _details} =
               TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "returns no_match for a port value with trailing garbage" do
      condition = %{
        "type" => "port",
        "operator" => "equals",
        "value" => "8080x"
      }

      request = %{
        method: "GET",
        path: "/",
        port: 8080
      }

      assert {:no_match, _details} =
               TestMatcher.evaluate_condition_with_details(condition, request)
    end
  end

  describe "evaluate_condition_with_details/2 - Header conditions" do
    test "returns match details for matching header" do
      condition = %{
        "type" => "header",
        "operator" => "equals",
        "field" => "authorization",
        "value" => "Bearer token123"
      }

      request = %{
        method: "GET",
        path: "/",
        headers: %{"authorization" => "Bearer token123"}
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "returns mismatch details with actual header value for non-matching header" do
      condition = %{
        "type" => "header",
        "operator" => "equals",
        "field" => "authorization",
        "value" => "Bearer token123"
      }

      request = %{
        method: "GET",
        path: "/",
        headers: %{"authorization" => "Bearer different_token"}
      }

      assert {:no_match, details} =
               TestMatcher.evaluate_condition_with_details(condition, request)

      assert details[:type] == "header"
      assert details[:expected] == "Bearer token123"
      assert details[:actual] == "Bearer different_token"
    end

    test "returns nil actual value when header is missing" do
      condition = %{
        "type" => "header",
        "operator" => "exists",
        "field" => "x-api-key"
      }

      request = %{
        method: "GET",
        path: "/",
        headers: %{}
      }

      assert {:no_match, details} =
               TestMatcher.evaluate_condition_with_details(condition, request)

      assert details[:type] == "header"
      assert details[:actual] == nil
    end
  end

  describe "evaluate_condition_with_details/2 - Query param conditions" do
    test "returns match details for matching query param" do
      condition = %{
        "type" => "query",
        "operator" => "equals",
        "field" => "status",
        "value" => "active"
      }

      request = %{
        method: "GET",
        path: "/",
        query_string: "status=active"
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "returns mismatch details with actual query param value for non-matching param" do
      condition = %{
        "type" => "query",
        "operator" => "equals",
        "field" => "status",
        "value" => "active"
      }

      request = %{
        method: "GET",
        path: "/",
        query_params: %{"status" => "inactive"}
      }

      assert {:no_match, details} =
               TestMatcher.evaluate_condition_with_details(condition, request)

      assert details[:type] == "query"
      assert details[:expected] == "active"
      assert details[:actual] == "inactive"
    end
  end

  describe "evaluate_condition_with_details/2 - Host conditions" do
    test "returns match details for matching host" do
      condition = %{
        "type" => "host",
        "operator" => "equals",
        "value" => "api.example.com"
      }

      request = %{
        method: "GET",
        path: "/",
        host: "api.example.com"
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "returns mismatch details with actual host for non-matching host" do
      condition = %{
        "type" => "host",
        "operator" => "equals",
        "value" => "api.example.com"
      }

      request = %{
        method: "GET",
        path: "/",
        host: "api.different.com"
      }

      assert {:no_match, details} =
               TestMatcher.evaluate_condition_with_details(condition, request)

      assert details[:type] == "host"
      assert details[:expected] == "api.example.com"
      assert details[:actual] == "api.different.com"
    end
  end

  describe "evaluate_condition_with_details/2 - Path conditions" do
    test "returns match details for matching path" do
      condition = %{
        "type" => "path",
        "operator" => "starts_with",
        "pattern" => "/api/v1"
      }

      request = %{
        method: "GET",
        path: "/api/v1/users"
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "returns mismatch details with actual path for non-matching path" do
      condition = %{
        "type" => "path",
        "operator" => "starts_with",
        "pattern" => "/api/v1"
      }

      request = %{
        method: "GET",
        path: "/api/v2/users"
      }

      assert {:no_match, details} =
               TestMatcher.evaluate_condition_with_details(condition, request)

      assert details[:type] == "path"
      assert details[:expected] == "/api/v1"
      assert details[:actual] == "/api/v2/users"
    end

    test "equals_with_query shows the query string as the request sent it" do
      condition = %{
        "type" => "path",
        "operator" => "equals_with_query",
        "pattern" => "/api/users?page=2"
      }

      # The params map sorts as b, page; the request sent page, b.
      request = %{
        method: "GET",
        path: "/api/users",
        query_string: "page=1&b=x%20y",
        query_params: %{"page" => "1", "b" => "x y"}
      }

      assert {:no_match, details} =
               TestMatcher.evaluate_condition_with_details(condition, request)

      assert details[:actual] == "/api/users?page=1&b=x%20y"
    end
  end

  describe "evaluate_condition_with_details/2 - Request body text conditions" do
    test "returns match details for matching body text" do
      condition = %{
        "type" => "request_body",
        "operator" => "contains",
        "value" => "important data"
      }

      request = %{
        method: "POST",
        path: "/",
        body: "This contains important data for the request"
      }

      assert {:match, _details} = TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "returns mismatch details with actual body for non-matching body text" do
      condition = %{
        "type" => "request_body",
        "operator" => "equals",
        "value" => "expected body"
      }

      request = %{
        method: "POST",
        path: "/",
        body: "actual body content"
      }

      assert {:no_match, details} =
               TestMatcher.evaluate_condition_with_details(condition, request)

      assert details[:type] == "request_body"
      assert details[:expected] == "expected body"
      assert details[:actual] == "actual body content"
    end
  end

  describe "evaluate_condition_with_details/2 - Proxy user conditions" do
    @user_id "5b0c3a1e-4a3f-4c1d-9d59-2b7f6f0f1a11"

    test "matches the authenticated proxy user" do
      condition = %{"type" => "proxy_user", "value" => @user_id}
      request = %{method: "GET", path: "/", auth_info: %{proxy_user_id: @user_id}}

      assert {:match, %{proxy_user: %{expected: @user_id, actual: @user_id}}} =
               TestMatcher.evaluate_condition_with_details(condition, request)
    end

    test "reports the actual proxy user on a mismatch, nil when there is none" do
      condition = %{"type" => "proxy_user", "value" => @user_id}
      other = Ecto.UUID.generate()

      assert {:no_match, %{type: "proxy_user", expected: @user_id, actual: ^other}} =
               TestMatcher.evaluate_condition_with_details(condition, %{
                 method: "GET",
                 path: "/",
                 auth_info: %{proxy_user_id: other}
               })

      assert {:no_match, %{type: "proxy_user", actual: nil}} =
               TestMatcher.evaluate_condition_with_details(condition, %{method: "GET", path: "/"})
    end
  end
end
