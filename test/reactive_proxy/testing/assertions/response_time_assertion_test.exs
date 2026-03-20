defmodule ReactiveProxy.Testing.Assertions.ResponseTimeAssertionTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.Assertions.ResponseTimeAssertion

  describe "evaluate/3 with less_than operator" do
    test "passes when response time is under limit" do
      # Config value is in ms, response_time_us is in µs
      config = %{"operator" => "less_than", "value" => 500}
      response = %{response_time_us: 250_000}

      assert {:ok, result} = ResponseTimeAssertion.evaluate(config, %{}, response)
      assert result.actual == 250_000
      assert result.expected == "< 500ms"
      assert result.passed == true
    end

    test "fails when response time equals limit" do
      config = %{"operator" => "less_than", "value" => 500}
      response = %{response_time_us: 500_000}

      assert {:error, reason} = ResponseTimeAssertion.evaluate(config, %{}, response)
      assert reason =~ "500"
      assert reason =~ "exceeds"
    end

    test "fails when response time exceeds limit" do
      config = %{"operator" => "less_than", "value" => 100}
      response = %{response_time_us: 250_000}

      assert {:error, reason} = ResponseTimeAssertion.evaluate(config, %{}, response)
      assert reason =~ "250"
      assert reason =~ "exceeds"
      assert reason =~ "100ms"
    end
  end

  describe "evaluate/3 with less_than_or_equal operator" do
    test "passes when response time is under limit" do
      config = %{"operator" => "less_than_or_equal", "value" => 500}
      response = %{response_time_us: 250_000}

      assert {:ok, result} = ResponseTimeAssertion.evaluate(config, %{}, response)
      assert result.actual == 250_000
      assert result.expected == "<= 500ms"
    end

    test "passes when response time equals limit" do
      config = %{"operator" => "less_than_or_equal", "value" => 500}
      response = %{response_time_us: 500_000}

      assert {:ok, result} = ResponseTimeAssertion.evaluate(config, %{}, response)
      assert result.actual == 500_000
      assert result.expected == "<= 500ms"
    end

    test "fails when response time exceeds limit" do
      config = %{"operator" => "less_than_or_equal", "value" => 100}
      response = %{response_time_us: 250_000}

      assert {:error, reason} = ResponseTimeAssertion.evaluate(config, %{}, response)
      assert reason =~ "250"
    end
  end

  describe "evaluate/3 with missing or invalid data" do
    test "fails when response time is not available" do
      config = %{"operator" => "less_than", "value" => 500}
      response = %{}

      assert {:error, reason} = ResponseTimeAssertion.evaluate(config, %{}, response)
      assert reason =~ "Response time not available"
    end

    test "fails when response time is nil" do
      config = %{"operator" => "less_than", "value" => 500}
      response = %{response_time_us: nil}

      assert {:error, reason} = ResponseTimeAssertion.evaluate(config, %{}, response)
      assert reason =~ "Response time not available"
    end

    test "fails with unknown operator" do
      config = %{"operator" => "equals", "value" => 500}
      response = %{response_time_us: 500}

      assert {:error, reason} = ResponseTimeAssertion.evaluate(config, %{}, response)
      assert reason =~ "Unknown operator"
    end
  end

  describe "validate_config/1" do
    test "accepts valid less_than configuration" do
      config = %{"operator" => "less_than", "value" => 500}

      assert :ok = ResponseTimeAssertion.validate_config(config)
    end

    test "accepts valid less_than_or_equal configuration" do
      config = %{"operator" => "less_than_or_equal", "value" => 1000}

      assert :ok = ResponseTimeAssertion.validate_config(config)
    end

    test "rejects missing value" do
      config = %{"operator" => "less_than"}

      assert {:error, reason} = ResponseTimeAssertion.validate_config(config)
      assert reason =~ "value"
      assert reason =~ "required"
    end

    test "rejects non-integer value" do
      config = %{"operator" => "less_than", "value" => "500"}

      assert {:error, reason} = ResponseTimeAssertion.validate_config(config)
      assert reason =~ "integer"
    end

    test "rejects negative value" do
      config = %{"operator" => "less_than", "value" => -100}

      assert {:error, reason} = ResponseTimeAssertion.validate_config(config)
      assert reason =~ "positive"
    end

    test "rejects zero value" do
      config = %{"operator" => "less_than", "value" => 0}

      assert {:error, reason} = ResponseTimeAssertion.validate_config(config)
      assert reason =~ "positive"
    end

    test "rejects invalid operator" do
      config = %{"operator" => "equals", "value" => 500}

      assert {:error, reason} = ResponseTimeAssertion.validate_config(config)
      assert reason =~ "operator"
    end

    test "rejects missing operator" do
      config = %{"value" => 500}

      assert {:error, reason} = ResponseTimeAssertion.validate_config(config)
      assert reason =~ "operator"
    end
  end

  describe "metadata functions" do
    test "type_label/0 returns human-readable label" do
      assert ResponseTimeAssertion.type_label() == "Response Time"
    end

    test "type_description/0 returns description" do
      description = ResponseTimeAssertion.type_description()
      assert is_binary(description)
      assert String.length(description) > 0
    end

    test "supported_operators/0 returns list of operators" do
      operators = ResponseTimeAssertion.supported_operators()
      assert is_list(operators)
      assert "less_than" in operators
      assert "less_than_or_equal" in operators
    end
  end
end
