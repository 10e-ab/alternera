defmodule AlterneraProxy.Testing.TestMatcherXmlConditionsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.TestMatcher

  describe "request_body_xml condition" do
    test "matches XML based on XPath value" do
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

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "does not match when XPath value differs" do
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

      refute TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "matches XPath element text content" do
      condition = %{
        "type" => "request_body_xml",
        "operator" => "xpath",
        "xpath" => "//user/name/text()",
        "expected_value" => "John"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s(<user><name>John</name><email>john@example.com</email></user>)
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "matches XPath existence (no expected value)" do
      condition = %{
        "type" => "request_body_xml",
        "operator" => "xpath",
        "xpath" => "//user/email"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s(<user><name>John</name><email>john@example.com</email></user>)
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "does not match when XPath does not exist" do
      condition = %{
        "type" => "request_body_xml",
        "operator" => "xpath",
        "xpath" => "//user/phone"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s(<user><name>John</name><email>john@example.com</email></user>)
      }

      refute TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "matches nested XPath" do
      condition = %{
        "type" => "request_body_xml",
        "operator" => "xpath",
        "xpath" => "//user/profile/subscription/text()",
        "expected_value" => "premium"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s(<user><profile><subscription>premium</subscription></profile></user>)
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "matches SOAP envelope" do
      condition = %{
        "type" => "request_body_xml",
        "operator" => "xpath",
        "xpath" => "//soap:Body/GetUser/UserId/text()",
        "expected_value" => "12345"
      }

      soap_body = """
      <soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">
        <soap:Header/>
        <soap:Body>
          <GetUser>
            <UserId>12345</UserId>
          </GetUser>
        </soap:Body>
      </soap:Envelope>
      """

      request = %{
        method: "POST",
        path: "/soap/service",
        body: soap_body
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "handles invalid XML gracefully" do
      condition = %{
        "type" => "request_body_xml",
        "operator" => "xpath",
        "xpath" => "//user/@role",
        "expected_value" => "admin"
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: "invalid xml <user"
      }

      refute TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "handles empty body gracefully" do
      condition = %{
        "type" => "request_body_xml",
        "operator" => "xpath",
        "xpath" => "//user/@role",
        "expected_value" => "admin"
      }

      request = %{
        method: "POST",
        path: "/api/users"
      }

      refute TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end

    test "case-insensitive string comparison" do
      condition = %{
        "type" => "request_body_xml",
        "operator" => "xpath",
        "xpath" => "//action/text()",
        "expected_value" => "CREATE"
      }

      request = %{
        method: "POST",
        path: "/api/actions",
        body: "<action>create</action>"
      }

      assert TestMatcher.matches?(%{conditions: %{"1" => condition}}, request)
    end
  end

  describe "combined conditions with XML matching" do
    test "matches when both path and XML conditions match" do
      conditions = %{
        "1" => %{
          "type" => "path",
          "operator" => "equals",
          "pattern" => "/api/users"
        },
        "2" => %{
          "type" => "request_body_xml",
          "operator" => "xpath",
          "xpath" => "//user/@role",
          "expected_value" => "admin"
        }
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s(<user role="admin"><name>John</name></user>)
      }

      assert TestMatcher.matches?(%{conditions: conditions}, request)
    end

    test "does not match when XML condition fails" do
      conditions = %{
        "1" => %{
          "type" => "path",
          "operator" => "equals",
          "pattern" => "/api/users"
        },
        "2" => %{
          "type" => "request_body_xml",
          "operator" => "xpath",
          "xpath" => "//user/@role",
          "expected_value" => "admin"
        }
      }

      request = %{
        method: "POST",
        path: "/api/users",
        body: ~s(<user role="user"><name>John</name></user>)
      }

      refute TestMatcher.matches?(%{conditions: conditions}, request)
    end

    test "matches complex multi-condition test with XML" do
      conditions = %{
        "1" => %{
          "type" => "method",
          "value" => "POST"
        },
        "2" => %{
          "type" => "path",
          "operator" => "starts_with",
          "pattern" => "/soap/"
        },
        "3" => %{
          "type" => "request_body_xml",
          "operator" => "xpath",
          "xpath" => "//soap:Body/GetUser/Role/text()",
          "expected_value" => "admin"
        }
      }

      soap_body = """
      <soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">
        <soap:Body>
          <GetUser>
            <Role>admin</Role>
          </GetUser>
        </soap:Body>
      </soap:Envelope>
      """

      request = %{
        method: "POST",
        path: "/soap/user-service",
        body: soap_body
      }

      assert TestMatcher.matches?(%{conditions: conditions}, request)
    end
  end
end
