defmodule ReactiveProxy.Testing.Assertions.StatusCodeAssertionTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.Assertions.StatusCodeAssertion

  describe "evaluate/3 with equals operator" do
    test "passes when status code matches exactly" do
      config = %{"operator" => "equals", "value" => 200}
      response = %{status: 200}

      assert {:ok, result} = StatusCodeAssertion.evaluate(config, %{}, response)
      assert result.actual == 200
      assert result.expected == 200
      assert result.passed == true
    end

    test "fails when status code does not match" do
      config = %{"operator" => "equals", "value" => 200}
      response = %{status: 404}

      assert {:error, reason} = StatusCodeAssertion.evaluate(config, %{}, response)
      assert reason =~ "404"
      assert reason =~ "200"
    end
  end

  describe "evaluate/3 with not_equals operator" do
    test "passes when status code is different" do
      config = %{"operator" => "not_equals", "value" => 500}
      response = %{status: 200}

      assert {:ok, result} = StatusCodeAssertion.evaluate(config, %{}, response)
      assert result.actual == 200
      assert result.expected == "not 500"
    end

    test "fails when status code matches" do
      config = %{"operator" => "not_equals", "value" => 404}
      response = %{status: 404}

      assert {:error, reason} = StatusCodeAssertion.evaluate(config, %{}, response)
      assert reason =~ "404"
      assert reason =~ "should not be"
    end
  end

  describe "evaluate/3 with one_of operator" do
    test "passes when status code is in the list" do
      config = %{"operator" => "one_of", "value" => [200, 201, 204]}
      response = %{status: 201}

      assert {:ok, result} = StatusCodeAssertion.evaluate(config, %{}, response)
      assert result.actual == 201
      assert result.expected =~ "one of"
    end

    test "fails when status code is not in the list" do
      config = %{"operator" => "one_of", "value" => [200, 201, 204]}
      response = %{status: 404}

      assert {:error, reason} = StatusCodeAssertion.evaluate(config, %{}, response)
      assert reason =~ "404"
      assert reason =~ "one of"
    end

    test "handles string values in list" do
      config = %{"operator" => "one_of", "value" => ["200", "201"]}
      response = %{status: 200}

      assert {:ok, _result} = StatusCodeAssertion.evaluate(config, %{}, response)
    end
  end

  describe "evaluate/3 with in_range operator" do
    test "passes when status code is within range (inclusive)" do
      config = %{"operator" => "in_range", "value" => [200, 299]}
      response = %{status: 250}

      assert {:ok, result} = StatusCodeAssertion.evaluate(config, %{}, response)
      assert result.actual == 250
      assert result.expected =~ "200-299"
    end

    test "passes when status code equals lower bound" do
      config = %{"operator" => "in_range", "value" => [200, 299]}
      response = %{status: 200}

      assert {:ok, _result} = StatusCodeAssertion.evaluate(config, %{}, response)
    end

    test "passes when status code equals upper bound" do
      config = %{"operator" => "in_range", "value" => [200, 299]}
      response = %{status: 299}

      assert {:ok, _result} = StatusCodeAssertion.evaluate(config, %{}, response)
    end

    test "fails when status code is below range" do
      config = %{"operator" => "in_range", "value" => [200, 299]}
      response = %{status: 199}

      assert {:error, reason} = StatusCodeAssertion.evaluate(config, %{}, response)
      assert reason =~ "199"
      assert reason =~ "200-299"
    end

    test "fails when status code is above range" do
      config = %{"operator" => "in_range", "value" => [200, 299]}
      response = %{status: 300}

      assert {:error, reason} = StatusCodeAssertion.evaluate(config, %{}, response)
      assert reason =~ "300"
    end
  end

  describe "evaluate/3 with success class (2xx)" do
    test "passes for any 2xx status code" do
      config = %{"operator" => "in_range", "value" => [200, 299]}

      for status <- [200, 201, 204, 250, 299] do
        response = %{status: status}
        assert {:ok, _result} = StatusCodeAssertion.evaluate(config, %{}, response)
      end
    end
  end

  describe "evaluate/3 with missing or invalid data" do
    test "fails when status code is not available" do
      config = %{"operator" => "equals", "value" => 200}
      response = %{}

      assert {:error, reason} = StatusCodeAssertion.evaluate(config, %{}, response)
      assert reason =~ "Status code not available"
    end

    test "fails when status code is nil" do
      config = %{"operator" => "equals", "value" => 200}
      response = %{status: nil}

      assert {:error, reason} = StatusCodeAssertion.evaluate(config, %{}, response)
      assert reason =~ "Status code not available"
    end

    test "fails with unknown operator" do
      config = %{"operator" => "contains", "value" => 200}
      response = %{status: 200}

      assert {:error, reason} = StatusCodeAssertion.evaluate(config, %{}, response)
      assert reason =~ "Unknown operator"
    end
  end

  describe "validate_config/1" do
    test "accepts valid equals configuration" do
      config = %{"operator" => "equals", "value" => 200}
      assert :ok = StatusCodeAssertion.validate_config(config)
    end

    test "accepts valid one_of configuration with list" do
      config = %{"operator" => "one_of", "value" => [200, 201, 204]}
      assert :ok = StatusCodeAssertion.validate_config(config)
    end

    test "accepts valid in_range configuration" do
      config = %{"operator" => "in_range", "value" => [200, 299]}
      assert :ok = StatusCodeAssertion.validate_config(config)
    end

    test "rejects missing value" do
      config = %{"operator" => "equals"}
      assert {:error, reason} = StatusCodeAssertion.validate_config(config)
      assert reason =~ "value"
    end

    test "rejects invalid status code (too low)" do
      config = %{"operator" => "equals", "value" => 99}
      assert {:error, reason} = StatusCodeAssertion.validate_config(config)
      assert reason =~ "100 and 599"
    end

    test "rejects invalid status code (too high)" do
      config = %{"operator" => "equals", "value" => 600}
      assert {:error, reason} = StatusCodeAssertion.validate_config(config)
      assert reason =~ "100 and 599"
    end

    test "rejects invalid operator" do
      config = %{"operator" => "contains", "value" => 200}
      assert {:error, reason} = StatusCodeAssertion.validate_config(config)
      assert reason =~ "operator"
    end

    test "rejects in_range with non-list value" do
      config = %{"operator" => "in_range", "value" => 200}
      assert {:error, reason} = StatusCodeAssertion.validate_config(config)
      assert reason =~ "range"
    end

    test "rejects in_range with wrong number of elements" do
      config = %{"operator" => "in_range", "value" => [200]}
      assert {:error, reason} = StatusCodeAssertion.validate_config(config)
      assert reason =~ "two elements"
    end
  end

  describe "metadata functions" do
    test "type_label/0 returns human-readable label" do
      assert StatusCodeAssertion.type_label() == "Status Code"
    end

    test "type_description/0 returns description" do
      description = StatusCodeAssertion.type_description()
      assert is_binary(description)
      assert String.length(description) > 0
    end

    test "supported_operators/0 returns list of operators" do
      operators = StatusCodeAssertion.supported_operators()
      assert is_list(operators)
      assert "equals" in operators
      assert "one_of" in operators
      assert "in_range" in operators
    end
  end
end
