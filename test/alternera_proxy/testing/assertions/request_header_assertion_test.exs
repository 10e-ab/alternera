defmodule AlterneraProxy.Testing.Assertions.RequestHeaderAssertionTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.Assertions.RequestHeaderAssertion

  describe "evaluate/3 with exists operator" do
    test "passes when header exists" do
      config = %{"operator" => "exists", "header_name" => "authorization"}
      request = %{headers: %{"authorization" => "Bearer token123"}}

      assert {:ok, message} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert message =~ "authorization"
      assert message =~ "present"
    end

    test "passes with case-insensitive header name" do
      config = %{"operator" => "exists", "header_name" => "Authorization"}
      request = %{headers: %{"authorization" => "Bearer token123"}}

      assert {:ok, _message} = RequestHeaderAssertion.evaluate(config, request, %{})
    end

    test "passes when header exists with list value" do
      config = %{"operator" => "exists", "header_name" => "accept"}
      request = %{headers: %{"accept" => ["application/json", "text/html"]}}

      assert {:ok, _message} = RequestHeaderAssertion.evaluate(config, request, %{})
    end

    test "fails when header does not exist" do
      config = %{"operator" => "exists", "header_name" => "x-api-key"}
      request = %{headers: %{"authorization" => "Bearer token123"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "x-api-key"
      assert reason =~ "not present"
    end

    test "fails when headers map is empty" do
      config = %{"operator" => "exists", "header_name" => "authorization"}
      request = %{headers: %{}}

      assert {:error, _reason} = RequestHeaderAssertion.evaluate(config, request, %{})
    end

    test "fails when request has no headers field" do
      config = %{"operator" => "exists", "header_name" => "authorization"}
      request = %{}

      assert {:error, _reason} = RequestHeaderAssertion.evaluate(config, request, %{})
    end
  end

  describe "evaluate/3 with absent operator" do
    test "passes when header does not exist" do
      config = %{"operator" => "absent", "header_name" => "x-deprecated"}
      request = %{headers: %{"authorization" => "Bearer token123"}}

      assert {:ok, message} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert message =~ "x-deprecated"
      assert message =~ "absent"
    end

    test "passes with case-insensitive header name" do
      config = %{"operator" => "absent", "header_name" => "X-Deprecated"}
      request = %{headers: %{"authorization" => "Bearer token123"}}

      assert {:ok, _message} = RequestHeaderAssertion.evaluate(config, request, %{})
    end

    test "fails when header exists" do
      config = %{"operator" => "absent", "header_name" => "authorization"}
      request = %{headers: %{"authorization" => "Bearer token123"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "authorization"
      assert reason =~ "should not be present"
    end

    test "fails when header exists with list value" do
      config = %{"operator" => "absent", "header_name" => "accept"}
      request = %{headers: %{"accept" => ["application/json"]}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "accept"
      assert reason =~ "should not be present"
    end
  end

  describe "evaluate/3 with equals operator" do
    test "passes when header value matches exactly" do
      config = %{
        "operator" => "equals",
        "header_name" => "content-type",
        "value" => "application/json"
      }

      request = %{headers: %{"content-type" => "application/json"}}

      assert {:ok, message} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert message =~ "content-type"
      assert message =~ "equals"
      assert message =~ "application/json"
    end

    test "passes with case-insensitive header name" do
      config = %{
        "operator" => "equals",
        "header_name" => "Content-Type",
        "value" => "application/json"
      }

      request = %{headers: %{"content-type" => "application/json"}}

      assert {:ok, _message} = RequestHeaderAssertion.evaluate(config, request, %{})
    end

    test "handles multi-value headers by checking first value" do
      config = %{
        "operator" => "equals",
        "header_name" => "accept",
        "value" => "application/json"
      }

      request = %{headers: %{"accept" => ["application/json", "text/html"]}}

      assert {:ok, _message} = RequestHeaderAssertion.evaluate(config, request, %{})
    end

    test "is case-sensitive for value matching" do
      config = %{
        "operator" => "equals",
        "header_name" => "content-type",
        "value" => "Application/JSON"
      }

      request = %{headers: %{"content-type" => "application/json"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "application/json"
      assert reason =~ "Application/JSON"
    end

    test "fails when header value does not match" do
      config = %{
        "operator" => "equals",
        "header_name" => "content-type",
        "value" => "application/json"
      }

      request = %{headers: %{"content-type" => "text/html"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "text/html"
      assert reason =~ "application/json"
    end

    test "fails when header does not exist" do
      config = %{
        "operator" => "equals",
        "header_name" => "content-type",
        "value" => "application/json"
      }

      request = %{headers: %{"authorization" => "Bearer token"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "not present"
    end

    test "fails when value is not provided" do
      config = %{
        "operator" => "equals",
        "header_name" => "content-type"
      }

      request = %{headers: %{"content-type" => "application/json"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "requires a value"
    end
  end

  describe "evaluate/3 with contains operator" do
    test "passes when header value contains substring" do
      config = %{
        "operator" => "contains",
        "header_name" => "authorization",
        "value" => "Bearer"
      }

      request = %{headers: %{"authorization" => "Bearer token123"}}

      assert {:ok, message} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert message =~ "authorization"
      assert message =~ "contains"
      assert message =~ "Bearer"
    end

    test "passes with substring at end of value" do
      config = %{
        "operator" => "contains",
        "header_name" => "user-agent",
        "value" => "Chrome"
      }

      request = %{headers: %{"user-agent" => "Mozilla/5.0 Chrome"}}

      assert {:ok, _message} = RequestHeaderAssertion.evaluate(config, request, %{})
    end

    test "is case-sensitive for substring matching" do
      config = %{
        "operator" => "contains",
        "header_name" => "authorization",
        "value" => "bearer"
      }

      request = %{headers: %{"authorization" => "Bearer token123"}}

      assert {:error, _reason} = RequestHeaderAssertion.evaluate(config, request, %{})
    end

    test "fails when header value does not contain substring" do
      config = %{
        "operator" => "contains",
        "header_name" => "authorization",
        "value" => "Basic"
      }

      request = %{headers: %{"authorization" => "Bearer token123"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "Bearer token123"
      assert reason =~ "does not contain"
      assert reason =~ "Basic"
    end

    test "fails when header does not exist" do
      config = %{
        "operator" => "contains",
        "header_name" => "x-api-key",
        "value" => "abc"
      }

      request = %{headers: %{"authorization" => "Bearer token"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "not present"
    end

    test "fails when value is not provided" do
      config = %{
        "operator" => "contains",
        "header_name" => "authorization"
      }

      request = %{headers: %{"authorization" => "Bearer token"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "requires a value"
    end
  end

  describe "evaluate/3 with matches operator" do
    test "passes when header value matches regex pattern" do
      config = %{
        "operator" => "matches",
        "header_name" => "authorization",
        "value" => "Bearer [A-Za-z0-9]+"
      }

      request = %{headers: %{"authorization" => "Bearer token123"}}

      assert {:ok, message} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert message =~ "authorization"
      assert message =~ "matches"
    end

    test "passes with complex regex pattern" do
      config = %{
        "operator" => "matches",
        "header_name" => "x-request-id",
        "value" => "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"
      }

      request = %{headers: %{"x-request-id" => "550e8400-e29b-41d4-a716-446655440000"}}

      assert {:ok, _message} = RequestHeaderAssertion.evaluate(config, request, %{})
    end

    test "fails when header value does not match pattern" do
      config = %{
        "operator" => "matches",
        "header_name" => "authorization",
        "value" => "Bearer [A-Za-z0-9]+"
      }

      request = %{headers: %{"authorization" => "Basic token123"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "Basic token123"
      assert reason =~ "does not match"
    end

    test "fails when header does not exist" do
      config = %{
        "operator" => "matches",
        "header_name" => "x-api-key",
        "value" => "[A-Za-z0-9]+"
      }

      request = %{headers: %{"authorization" => "Bearer token"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "not present"
    end

    test "fails with invalid regex pattern" do
      config = %{
        "operator" => "matches",
        "header_name" => "authorization",
        "value" => "[invalid(regex"
      }

      request = %{headers: %{"authorization" => "Bearer token123"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "Invalid regex"
    end

    test "fails when value is not provided" do
      config = %{
        "operator" => "matches",
        "header_name" => "authorization"
      }

      request = %{headers: %{"authorization" => "Bearer token"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "requires a value"
    end
  end

  describe "evaluate/3 with invalid configuration" do
    test "fails when header_name is missing" do
      config = %{"operator" => "exists"}
      request = %{headers: %{"authorization" => "Bearer token"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "header_name is required"
    end

    test "fails with unknown operator" do
      config = %{
        "operator" => "unknown",
        "header_name" => "authorization"
      }

      request = %{headers: %{"authorization" => "Bearer token"}}

      assert {:error, reason} = RequestHeaderAssertion.evaluate(config, request, %{})
      assert reason =~ "Unknown operator"
    end
  end

  describe "evaluate/3 with the builder's operator spellings" do
    test "not_exists behaves as absent" do
      config = %{"operator" => "not_exists", "header_name" => "x-debug"}

      assert {:ok, _} = RequestHeaderAssertion.evaluate(config, %{headers: %{}}, %{})

      assert {:error, _} =
               RequestHeaderAssertion.evaluate(config, %{headers: %{"x-debug" => "1"}}, %{})
    end

    test "matches_regex behaves as matches" do
      config = %{
        "operator" => "matches_regex",
        "header_name" => "content-type",
        "value" => "application/(json|xml)"
      }

      request = %{headers: %{"content-type" => "application/json"}}
      assert {:ok, _} = RequestHeaderAssertion.evaluate(config, request, %{})

      request = %{headers: %{"content-type" => "text/plain"}}
      assert {:error, _} = RequestHeaderAssertion.evaluate(config, request, %{})
    end
  end

  describe "supported_operators/0" do
    test "lists both the builder's spellings and the historical aliases" do
      operators = RequestHeaderAssertion.supported_operators()
      assert "exists" in operators
      assert "not_exists" in operators
      assert "absent" in operators
      assert "equals" in operators
      assert "contains" in operators
      assert "matches_regex" in operators
      assert "matches" in operators
    end
  end
end
