defmodule AlterneraProxy.Testing.Assertions.RequestMethodAssertionTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.Assertions.RequestMethodAssertion

  describe "evaluate/3 with equals operator" do
    test "passes when method matches exactly" do
      config = %{"operator" => "equals", "value" => "POST"}
      request = %{method: "POST"}

      assert {:ok, message} = RequestMethodAssertion.evaluate(config, request, %{})
      assert message =~ "POST"
    end

    test "is case-insensitive for method matching" do
      config = %{"operator" => "equals", "value" => "post"}
      request = %{method: "POST"}

      assert {:ok, message} = RequestMethodAssertion.evaluate(config, request, %{})
      assert message =~ "POST"
    end

    test "passes when method is lowercase in request" do
      config = %{"operator" => "equals", "value" => "GET"}
      request = %{method: "get"}

      assert {:ok, _message} = RequestMethodAssertion.evaluate(config, request, %{})
    end

    test "passes with all common HTTP methods" do
      methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

      for method <- methods do
        config = %{"operator" => "equals", "value" => method}
        request = %{method: method}

        assert {:ok, _message} = RequestMethodAssertion.evaluate(config, request, %{})
      end
    end

    test "fails when method does not match" do
      config = %{"operator" => "equals", "value" => "POST"}
      request = %{method: "GET"}

      assert {:error, reason} = RequestMethodAssertion.evaluate(config, request, %{})
      assert reason =~ "GET"
      assert reason =~ "POST"
      assert reason =~ "expected"
    end

    test "fails when method is missing from request" do
      config = %{"operator" => "equals", "value" => "POST"}
      request = %{}

      assert {:error, reason} = RequestMethodAssertion.evaluate(config, request, %{})
      assert reason =~ "method not available"
    end

    test "fails when value is not provided" do
      config = %{"operator" => "equals"}
      request = %{method: "GET"}

      assert {:error, reason} = RequestMethodAssertion.evaluate(config, request, %{})
      assert reason =~ "requires a string value"
    end

    test "fails when value is not a string" do
      config = %{"operator" => "equals", "value" => ["POST"]}
      request = %{method: "POST"}

      assert {:error, reason} = RequestMethodAssertion.evaluate(config, request, %{})
      assert reason =~ "requires a string value"
    end
  end

  describe "evaluate/3 with one_of operator" do
    test "passes when method is in allowed list" do
      config = %{"operator" => "one_of", "value" => ["GET", "POST"]}
      request = %{method: "GET"}

      assert {:ok, message} = RequestMethodAssertion.evaluate(config, request, %{})
      assert message =~ "GET"
      assert message =~ "allowed"
    end

    test "is case-insensitive for method matching" do
      config = %{"operator" => "one_of", "value" => ["get", "post"]}
      request = %{method: "POST"}

      assert {:ok, _message} = RequestMethodAssertion.evaluate(config, request, %{})
    end

    test "passes when method is lowercase in request" do
      config = %{"operator" => "one_of", "value" => ["GET", "HEAD"]}
      request = %{method: "head"}

      assert {:ok, _message} = RequestMethodAssertion.evaluate(config, request, %{})
    end

    test "passes with single method in list" do
      config = %{"operator" => "one_of", "value" => ["DELETE"]}
      request = %{method: "DELETE"}

      assert {:ok, _message} = RequestMethodAssertion.evaluate(config, request, %{})
    end

    test "passes with safe methods list" do
      config = %{"operator" => "one_of", "value" => ["GET", "HEAD", "OPTIONS"]}
      request = %{method: "HEAD"}

      assert {:ok, _message} = RequestMethodAssertion.evaluate(config, request, %{})
    end

    test "fails when method is not in allowed list" do
      config = %{"operator" => "one_of", "value" => ["GET", "POST"]}
      request = %{method: "DELETE"}

      assert {:error, reason} = RequestMethodAssertion.evaluate(config, request, %{})
      assert reason =~ "DELETE"
      assert reason =~ "must be one of"
      assert reason =~ "GET"
      assert reason =~ "POST"
    end

    test "fails when method is missing from request" do
      config = %{"operator" => "one_of", "value" => ["GET", "POST"]}
      request = %{}

      assert {:error, reason} = RequestMethodAssertion.evaluate(config, request, %{})
      assert reason =~ "method not available"
    end

    test "fails when value is not provided" do
      config = %{"operator" => "one_of"}
      request = %{method: "GET"}

      assert {:error, reason} = RequestMethodAssertion.evaluate(config, request, %{})
      assert reason =~ "requires a list"
    end

    test "fails when value is not a list" do
      config = %{"operator" => "one_of", "value" => "GET"}
      request = %{method: "GET"}

      assert {:error, reason} = RequestMethodAssertion.evaluate(config, request, %{})
      assert reason =~ "requires a list"
    end

    test "fails when value is an empty list" do
      config = %{"operator" => "one_of", "value" => []}
      request = %{method: "GET"}

      assert {:error, reason} = RequestMethodAssertion.evaluate(config, request, %{})
      assert reason =~ "GET"
      assert reason =~ "must be one of"
    end
  end

  describe "evaluate/3 with invalid configuration" do
    test "defaults to equals operator when not specified" do
      config = %{"value" => "POST"}
      request = %{method: "POST"}

      assert {:ok, _message} = RequestMethodAssertion.evaluate(config, request, %{})
    end

    test "fails with unknown operator" do
      config = %{"operator" => "unknown", "value" => "GET"}
      request = %{method: "GET"}

      assert {:error, reason} = RequestMethodAssertion.evaluate(config, request, %{})
      assert reason =~ "Unknown operator"
    end
  end

  describe "supported_operators/0" do
    test "returns list of supported operators" do
      operators = RequestMethodAssertion.supported_operators()
      assert "equals" in operators
      assert "one_of" in operators
      assert length(operators) == 2
    end
  end

  describe "edge cases" do
    test "handles method as atom" do
      config = %{"operator" => "equals", "value" => "GET"}
      request = %{method: :GET}

      assert {:ok, _message} = RequestMethodAssertion.evaluate(config, request, %{})
    end

    test "handles method with mixed case" do
      config = %{"operator" => "equals", "value" => "PaTcH"}
      request = %{method: "patch"}

      assert {:ok, _message} = RequestMethodAssertion.evaluate(config, request, %{})
    end

    test "handles non-standard HTTP methods" do
      config = %{"operator" => "equals", "value" => "PROPFIND"}
      request = %{method: "PROPFIND"}

      assert {:ok, _message} = RequestMethodAssertion.evaluate(config, request, %{})
    end
  end
end
