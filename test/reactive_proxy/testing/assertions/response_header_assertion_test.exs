defmodule ReactiveProxy.Testing.Assertions.ResponseHeaderAssertionTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.Assertions.ResponseHeaderAssertion

  describe "evaluate/3 with exists operator" do
    test "passes when header exists" do
      config = %{"operator" => "exists", "header_name" => "content-type"}
      response = %{headers: %{"content-type" => ["application/json"]}}

      assert {:ok, result} = ResponseHeaderAssertion.evaluate(config, %{}, response)
      assert result.header == "content-type"
      assert result.passed == true
    end

    test "passes with case-insensitive header name" do
      config = %{"operator" => "exists", "header_name" => "Content-Type"}
      response = %{headers: %{"content-type" => ["application/json"]}}

      assert {:ok, _result} = ResponseHeaderAssertion.evaluate(config, %{}, response)
    end

    test "fails when header does not exist" do
      config = %{"operator" => "exists", "header_name" => "x-custom-header"}
      response = %{headers: %{"content-type" => ["application/json"]}}

      assert {:error, reason} = ResponseHeaderAssertion.evaluate(config, %{}, response)
      assert reason =~ "x-custom-header"
      assert reason =~ "not found"
    end
  end

  describe "evaluate/3 with not_exists operator" do
    test "passes when header does not exist" do
      config = %{"operator" => "not_exists", "header_name" => "x-custom"}
      response = %{headers: %{"content-type" => ["application/json"]}}

      assert {:ok, result} = ResponseHeaderAssertion.evaluate(config, %{}, response)
      assert result.header == "x-custom"
      assert result.passed == true
    end

    test "fails when header exists" do
      config = %{"operator" => "not_exists", "header_name" => "content-type"}
      response = %{headers: %{"content-type" => ["application/json"]}}

      assert {:error, reason} = ResponseHeaderAssertion.evaluate(config, %{}, response)
      assert reason =~ "content-type"
      assert reason =~ "should not exist"
    end
  end

  describe "evaluate/3 with equals operator" do
    test "passes when header value matches exactly" do
      config = %{
        "operator" => "equals",
        "header_name" => "content-type",
        "value" => "application/json"
      }

      response = %{headers: %{"content-type" => ["application/json"]}}

      assert {:ok, result} = ResponseHeaderAssertion.evaluate(config, %{}, response)
      assert result.actual == "application/json"
      assert result.expected == "application/json"
    end

    test "handles multi-value headers by checking first value" do
      config = %{
        "operator" => "equals",
        "header_name" => "set-cookie",
        "value" => "session=abc123"
      }

      response = %{headers: %{"set-cookie" => ["session=abc123", "other=xyz"]}}

      assert {:ok, _result} = ResponseHeaderAssertion.evaluate(config, %{}, response)
    end

    test "fails when header value does not match" do
      config = %{
        "operator" => "equals",
        "header_name" => "content-type",
        "value" => "text/html"
      }

      response = %{headers: %{"content-type" => ["application/json"]}}

      assert {:error, reason} = ResponseHeaderAssertion.evaluate(config, %{}, response)
      assert reason =~ "text/html"
      assert reason =~ "application/json"
    end
  end

  describe "evaluate/3 with contains operator" do
    test "passes when header value contains substring" do
      config = %{
        "operator" => "contains",
        "header_name" => "content-type",
        "value" => "json"
      }

      response = %{headers: %{"content-type" => ["application/json; charset=utf-8"]}}

      assert {:ok, result} = ResponseHeaderAssertion.evaluate(config, %{}, response)
      assert result.passed == true
    end

    test "is case-sensitive for value matching" do
      config = %{
        "operator" => "contains",
        "header_name" => "content-type",
        "value" => "JSON"
      }

      response = %{headers: %{"content-type" => ["application/json"]}}

      assert {:error, _reason} = ResponseHeaderAssertion.evaluate(config, %{}, response)
    end

    test "fails when header value does not contain substring" do
      config = %{
        "operator" => "contains",
        "header_name" => "content-type",
        "value" => "xml"
      }

      response = %{headers: %{"content-type" => ["application/json"]}}

      assert {:error, reason} = ResponseHeaderAssertion.evaluate(config, %{}, response)
      assert reason =~ "xml"
    end
  end

  describe "evaluate/3 with matches_regex operator" do
    test "passes when header value matches regex pattern" do
      config = %{
        "operator" => "matches_regex",
        "header_name" => "content-type",
        "value" => "application/(json|xml)"
      }

      response = %{headers: %{"content-type" => ["application/json"]}}

      assert {:ok, result} = ResponseHeaderAssertion.evaluate(config, %{}, response)
      assert result.passed == true
    end

    test "supports complex regex patterns" do
      config = %{
        "operator" => "matches_regex",
        "header_name" => "set-cookie",
        "value" => "session=[a-f0-9]+"
      }

      response = %{headers: %{"set-cookie" => ["session=abc123def"]}}

      assert {:ok, _result} = ResponseHeaderAssertion.evaluate(config, %{}, response)
    end

    test "fails when regex does not match" do
      config = %{
        "operator" => "matches_regex",
        "header_name" => "content-type",
        "value" => "text/.*"
      }

      response = %{headers: %{"content-type" => ["application/json"]}}

      assert {:error, reason} = ResponseHeaderAssertion.evaluate(config, %{}, response)
      assert reason =~ "does not match"
    end

    test "fails with invalid regex" do
      config = %{
        "operator" => "matches_regex",
        "header_name" => "content-type",
        "value" => "[invalid("
      }

      response = %{headers: %{"content-type" => ["application/json"]}}

      assert {:error, reason} = ResponseHeaderAssertion.evaluate(config, %{}, response)
      assert reason =~ "Invalid regex"
    end
  end

  describe "evaluate/3 with missing data" do
    test "fails when headers not available" do
      config = %{"operator" => "exists", "header_name" => "content-type"}
      response = %{}

      assert {:error, reason} = ResponseHeaderAssertion.evaluate(config, %{}, response)
      assert reason =~ "Response headers not available"
    end

    test "fails when header_name is missing from config" do
      config = %{"operator" => "exists"}
      response = %{headers: %{}}

      assert {:error, reason} = ResponseHeaderAssertion.evaluate(config, %{}, response)
      assert reason =~ "Configuration error: header_name is required"
    end
  end

  describe "validate_config/1" do
    test "accepts valid exists configuration" do
      config = %{"operator" => "exists", "header_name" => "content-type"}
      assert :ok = ResponseHeaderAssertion.validate_config(config)
    end

    test "accepts valid equals configuration" do
      config = %{
        "operator" => "equals",
        "header_name" => "content-type",
        "value" => "application/json"
      }

      assert :ok = ResponseHeaderAssertion.validate_config(config)
    end

    test "rejects missing header_name" do
      config = %{"operator" => "exists"}
      assert {:error, reason} = ResponseHeaderAssertion.validate_config(config)
      assert reason =~ "header_name"
    end

    test "rejects empty header_name" do
      config = %{"operator" => "exists", "header_name" => ""}
      assert {:error, reason} = ResponseHeaderAssertion.validate_config(config)
      assert reason =~ "header_name"
    end

    test "rejects missing value for operators that require it" do
      config = %{"operator" => "equals", "header_name" => "content-type"}
      assert {:error, reason} = ResponseHeaderAssertion.validate_config(config)
      assert reason =~ "value"
    end

    test "accepts missing value for exists/not_exists operators" do
      config = %{"operator" => "exists", "header_name" => "content-type"}
      assert :ok = ResponseHeaderAssertion.validate_config(config)
    end

    test "rejects invalid operator" do
      config = %{"operator" => "invalid", "header_name" => "content-type"}
      assert {:error, reason} = ResponseHeaderAssertion.validate_config(config)
      assert reason =~ "operator"
    end
  end

  describe "metadata functions" do
    test "type_label/0 returns human-readable label" do
      assert ResponseHeaderAssertion.type_label() == "Response Header"
    end

    test "type_description/0 returns description" do
      description = ResponseHeaderAssertion.type_description()
      assert is_binary(description)
      assert String.length(description) > 0
    end

    test "supported_operators/0 returns list of operators" do
      operators = ResponseHeaderAssertion.supported_operators()
      assert is_list(operators)
      assert "exists" in operators
      assert "equals" in operators
      assert "contains" in operators
      assert "matches_regex" in operators
    end
  end
end
