defmodule AlterneraProxy.Testing.Assertions.RequestQueryAssertionTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.Assertions.RequestQueryAssertion

  describe "evaluate/3 with exists operator" do
    test "passes when parameter exists" do
      config = %{"operator" => "exists", "param_name" => "api_key"}
      request = %{query_params: %{"api_key" => "abc123"}}

      assert {:ok, message} = RequestQueryAssertion.evaluate(config, request, %{})
      assert message =~ "api_key"
      assert message =~ "present"
    end

    test "passes when parameter exists with empty value" do
      config = %{"operator" => "exists", "param_name" => "debug"}
      request = %{query_params: %{"debug" => ""}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "passes when parameter exists with list value" do
      config = %{"operator" => "exists", "param_name" => "tag"}
      request = %{query_params: %{"tag" => ["red", "blue"]}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "is case-sensitive for parameter names" do
      config = %{"operator" => "exists", "param_name" => "ApiKey"}
      request = %{query_params: %{"api_key" => "abc123"}}

      assert {:error, reason} = RequestQueryAssertion.evaluate(config, request, %{})
      assert reason =~ "ApiKey"
      assert reason =~ "not present"
    end

    test "fails when parameter does not exist" do
      config = %{"operator" => "exists", "param_name" => "api_key"}
      request = %{query_params: %{"version" => "v2"}}

      assert {:error, reason} = RequestQueryAssertion.evaluate(config, request, %{})
      assert reason =~ "api_key"
      assert reason =~ "not present"
    end

    test "fails when query_params is empty" do
      config = %{"operator" => "exists", "param_name" => "api_key"}
      request = %{query_params: %{}}

      assert {:error, _reason} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "fails when request has no query_params field" do
      config = %{"operator" => "exists", "param_name" => "api_key"}
      request = %{}

      assert {:error, _reason} = RequestQueryAssertion.evaluate(config, request, %{})
    end
  end

  describe "evaluate/3 with absent operator" do
    test "passes when parameter does not exist" do
      config = %{"operator" => "absent", "param_name" => "debug"}
      request = %{query_params: %{"api_key" => "abc123"}}

      assert {:ok, message} = RequestQueryAssertion.evaluate(config, request, %{})
      assert message =~ "debug"
      assert message =~ "absent"
    end

    test "passes when query_params is empty" do
      config = %{"operator" => "absent", "param_name" => "debug"}
      request = %{query_params: %{}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "is case-sensitive for parameter names" do
      config = %{"operator" => "absent", "param_name" => "Debug"}
      request = %{query_params: %{"debug" => "true"}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "fails when parameter exists" do
      config = %{"operator" => "absent", "param_name" => "debug"}
      request = %{query_params: %{"debug" => "true"}}

      assert {:error, reason} = RequestQueryAssertion.evaluate(config, request, %{})
      assert reason =~ "debug"
      assert reason =~ "should not be present"
      assert reason =~ "true"
    end

    test "fails when parameter exists with list value" do
      config = %{"operator" => "absent", "param_name" => "tag"}
      request = %{query_params: %{"tag" => ["red", "blue"]}}

      assert {:error, reason} = RequestQueryAssertion.evaluate(config, request, %{})
      assert reason =~ "tag"
      assert reason =~ "should not be present"
    end
  end

  describe "evaluate/3 with equals operator" do
    test "passes when parameter value matches exactly" do
      config = %{
        "operator" => "equals",
        "param_name" => "version",
        "value" => "v2"
      }

      request = %{query_params: %{"version" => "v2"}}

      assert {:ok, message} = RequestQueryAssertion.evaluate(config, request, %{})
      assert message =~ "version"
      assert message =~ "equals"
      assert message =~ "v2"
    end

    test "is case-sensitive for value matching" do
      config = %{
        "operator" => "equals",
        "param_name" => "status",
        "value" => "Active"
      }

      request = %{query_params: %{"status" => "active"}}

      assert {:error, reason} = RequestQueryAssertion.evaluate(config, request, %{})
      assert reason =~ "active"
      assert reason =~ "Active"
    end

    test "handles multi-value parameters by checking first value" do
      config = %{
        "operator" => "equals",
        "param_name" => "tag",
        "value" => "red"
      }

      request = %{query_params: %{"tag" => ["red", "blue"]}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "passes with numeric string values" do
      config = %{
        "operator" => "equals",
        "param_name" => "page",
        "value" => "1"
      }

      request = %{query_params: %{"page" => "1"}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "passes with special characters in value" do
      config = %{
        "operator" => "equals",
        "param_name" => "filter",
        "value" => "user@example.com"
      }

      request = %{query_params: %{"filter" => "user@example.com"}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "fails when parameter value does not match" do
      config = %{
        "operator" => "equals",
        "param_name" => "version",
        "value" => "v2"
      }

      request = %{query_params: %{"version" => "v1"}}

      assert {:error, reason} = RequestQueryAssertion.evaluate(config, request, %{})
      assert reason =~ "v1"
      assert reason =~ "v2"
    end

    test "fails when parameter does not exist" do
      config = %{
        "operator" => "equals",
        "param_name" => "version",
        "value" => "v2"
      }

      request = %{query_params: %{"page" => "1"}}

      assert {:error, reason} = RequestQueryAssertion.evaluate(config, request, %{})
      assert reason =~ "version"
      assert reason =~ "not present"
    end

    test "fails when value is not provided" do
      config = %{
        "operator" => "equals",
        "param_name" => "version"
      }

      request = %{query_params: %{"version" => "v2"}}

      assert {:error, reason} = RequestQueryAssertion.evaluate(config, request, %{})
      assert reason =~ "requires a value"
    end
  end

  describe "evaluate/3 with contains operator" do
    test "passes when parameter value contains substring" do
      config = %{
        "operator" => "contains",
        "param_name" => "filter",
        "value" => "active"
      }

      request = %{query_params: %{"filter" => "status:active"}}

      assert {:ok, message} = RequestQueryAssertion.evaluate(config, request, %{})
      assert message =~ "filter"
      assert message =~ "contains"
      assert message =~ "active"
    end

    test "passes with substring at start of value" do
      config = %{
        "operator" => "contains",
        "param_name" => "search",
        "value" => "user"
      }

      request = %{query_params: %{"search" => "username"}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "passes with substring at end of value" do
      config = %{
        "operator" => "contains",
        "param_name" => "email",
        "value" => "example.com"
      }

      request = %{query_params: %{"email" => "user@example.com"}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "is case-sensitive for substring matching" do
      config = %{
        "operator" => "contains",
        "param_name" => "filter",
        "value" => "Active"
      }

      request = %{query_params: %{"filter" => "status:active"}}

      assert {:error, _reason} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "handles multi-value parameters by checking first value" do
      config = %{
        "operator" => "contains",
        "param_name" => "tag",
        "value" => "red"
      }

      request = %{query_params: %{"tag" => ["red-color", "blue"]}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "fails when parameter value does not contain substring" do
      config = %{
        "operator" => "contains",
        "param_name" => "filter",
        "value" => "inactive"
      }

      request = %{query_params: %{"filter" => "status:active"}}

      assert {:error, reason} = RequestQueryAssertion.evaluate(config, request, %{})
      assert reason =~ "status:active"
      assert reason =~ "does not contain"
      assert reason =~ "inactive"
    end

    test "fails when parameter does not exist" do
      config = %{
        "operator" => "contains",
        "param_name" => "filter",
        "value" => "active"
      }

      request = %{query_params: %{"page" => "1"}}

      assert {:error, reason} = RequestQueryAssertion.evaluate(config, request, %{})
      assert reason =~ "filter"
      assert reason =~ "not present"
    end

    test "fails when value is not provided" do
      config = %{
        "operator" => "contains",
        "param_name" => "filter"
      }

      request = %{query_params: %{"filter" => "active"}}

      assert {:error, reason} = RequestQueryAssertion.evaluate(config, request, %{})
      assert reason =~ "requires a value"
    end
  end

  describe "evaluate/3 with invalid configuration" do
    test "fails when param_name is missing" do
      config = %{"operator" => "exists"}
      request = %{query_params: %{"api_key" => "abc123"}}

      assert {:error, reason} = RequestQueryAssertion.evaluate(config, request, %{})
      assert reason =~ "param_name is required"
    end

    test "fails with unknown operator" do
      config = %{
        "operator" => "unknown",
        "param_name" => "api_key"
      }

      request = %{query_params: %{"api_key" => "abc123"}}

      assert {:error, reason} = RequestQueryAssertion.evaluate(config, request, %{})
      assert reason =~ "Unknown operator"
    end

    test "defaults to exists operator when not specified" do
      config = %{"param_name" => "api_key"}
      request = %{query_params: %{"api_key" => "abc123"}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end
  end

  describe "evaluate/3 with the builder's operator spelling" do
    test "not_exists behaves as absent" do
      config = %{"operator" => "not_exists", "param_name" => "debug"}

      assert {:ok, _} =
               RequestQueryAssertion.evaluate(config, %{query_params: %{"a" => "1"}}, %{})

      assert {:error, _} =
               RequestQueryAssertion.evaluate(config, %{query_params: %{"debug" => "1"}}, %{})
    end
  end

  describe "supported_operators/0" do
    test "lists both the builder's spelling and the historical alias" do
      operators = RequestQueryAssertion.supported_operators()
      assert "exists" in operators
      assert "not_exists" in operators
      assert "absent" in operators
      assert "equals" in operators
      assert "contains" in operators
      assert length(operators) == 5
    end
  end

  describe "edge cases" do
    test "handles URL-encoded parameter names" do
      config = %{"operator" => "exists", "param_name" => "user[name]"}
      request = %{query_params: %{"user[name]" => "john"}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "handles empty string parameter value with exists" do
      config = %{"operator" => "exists", "param_name" => "empty"}
      request = %{query_params: %{"empty" => ""}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "handles empty string parameter value with equals" do
      config = %{
        "operator" => "equals",
        "param_name" => "empty",
        "value" => ""
      }

      request = %{query_params: %{"empty" => ""}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "handles parameter with spaces in value" do
      config = %{
        "operator" => "contains",
        "param_name" => "q",
        "value" => "hello"
      }

      request = %{query_params: %{"q" => "hello world"}}

      assert {:ok, _message} = RequestQueryAssertion.evaluate(config, request, %{})
    end

    test "handles empty list as parameter value" do
      config = %{"operator" => "exists", "param_name" => "tag"}
      request = %{query_params: %{"tag" => []}}

      assert {:error, _reason} = RequestQueryAssertion.evaluate(config, request, %{})
    end
  end
end
