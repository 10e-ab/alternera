defmodule AlterneraProxy.Testing.Assertions.ResponseTimeAssertion do
  @moduledoc """
  Asserts that response time meets specified criteria.

  This assertion validates that the time taken to receive a response
  from the target server is within acceptable limits. Useful for:

  - Performance monitoring
  - SLA verification
  - Detecting slow endpoints
  - API response time tracking

  ## Supported Operators

  - `less_than`: Response time must be strictly less than the value
  - `less_than_or_equal`: Response time must be less than or equal to the value

  ## Configuration Example

      %{
        "type" => "response_time",
        "operator" => "less_than",
        "value" => 500,  # milliseconds
        "description" => "API should respond in under 500ms"
      }

  ## Value

  The value field should be an integer representing milliseconds.
  Typical values might be:
  - 100ms for very fast endpoints
  - 500ms for standard API endpoints
  - 1000ms for slower operations
  - 3000ms for complex queries
  """

  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  @impl true
  def evaluate(config, _request, response) do
    actual_time_us = Map.get(response, :response_time_us)
    # Config value is in milliseconds (user-facing), convert to µs for comparison
    max_time_ms = Map.get(config, "value")
    max_time_us = if max_time_ms, do: max_time_ms * 1000
    operator = Map.get(config, "operator", "less_than")
    actual_ms = if actual_time_us, do: Float.round(actual_time_us / 1000, 1)

    cond do
      actual_time_us == nil ->
        {:error, "Response time not available"}

      operator == "less_than" and actual_time_us < max_time_us ->
        {:ok,
         %{
           actual: actual_time_us,
           actual_ms: actual_ms,
           expected: "< #{max_time_ms}ms",
           passed: true
         }}

      operator == "less_than_or_equal" and actual_time_us <= max_time_us ->
        {:ok,
         %{
           actual: actual_time_us,
           actual_ms: actual_ms,
           expected: "<= #{max_time_ms}ms",
           passed: true
         }}

      operator in ["less_than", "less_than_or_equal"] ->
        {:error, "Response time #{actual_ms}ms exceeds limit #{max_time_ms}ms"}

      true ->
        {:error, "Unknown operator: #{operator}"}
    end
  end

  @impl true
  def validate_config(config) do
    with {:ok, _} <- validate_operator(config),
         {:ok, _} <- validate_value(config) do
      :ok
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def supported_operators do
    ["less_than", "less_than_or_equal"]
  end

  @impl true
  def type_label do
    "Response Time"
  end

  @impl true
  def type_description do
    "Validates that the response time is within specified limits"
  end

  # Private validation helpers

  defp validate_operator(config) do
    operator = Map.get(config, "operator")

    cond do
      operator == nil ->
        {:error, "operator is required"}

      operator not in supported_operators() ->
        {:error,
         "operator must be one of: #{Enum.join(supported_operators(), ", ")}. Got: #{operator}"}

      true ->
        {:ok, operator}
    end
  end

  defp validate_value(config) do
    value = Map.get(config, "value")

    cond do
      value == nil ->
        {:error, "value is required"}

      not is_integer(value) ->
        {:error, "value must be an integer (milliseconds)"}

      value <= 0 ->
        {:error, "value must be positive"}

      true ->
        {:ok, value}
    end
  end
end
