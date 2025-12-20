defmodule ReactiveProxy.Testing.Assertions.StatusCodeAssertion do
  @moduledoc """
  Asserts that HTTP status code meets specified criteria.

  This assertion validates the HTTP status code of the response.
  Useful for:

  - Verifying successful responses (2xx)
  - Detecting error conditions (4xx, 5xx)
  - Checking specific status codes
  - Validating redirect behavior (3xx)

  ## Supported Operators

  - `equals`: Status code must exactly match the value
  - `not_equals`: Status code must not match the value
  - `one_of`: Status code must be one of the values in the list
  - `in_range`: Status code must be within the specified range (inclusive)

  ## Configuration Examples

      # Exact match
      %{
        "type" => "status_code",
        "operator" => "equals",
        "value" => 200,
        "description" => "Should return 200 OK"
      }

      # Multiple acceptable codes
      %{
        "type" => "status_code",
        "operator" => "one_of",
        "value" => [200, 201, 204],
        "description" => "Should return success code"
      }

      # Range match (all 2xx codes)
      %{
        "type" => "status_code",
        "operator" => "in_range",
        "value" => [200, 299],
        "description" => "Should return 2xx success"
      }

  ## Value Format

  - For `equals` and `not_equals`: single integer (100-599)
  - For `one_of`: list of integers
  - For `in_range`: list of two integers [min, max]
  """

  @behaviour ReactiveProxy.Testing.Assertions.Assertion

  @impl true
  def evaluate(config, _request, response) do
    actual_status = Map.get(response, :status)
    operator = Map.get(config, "operator", "equals")
    expected_value = Map.get(config, "value")

    cond do
      actual_status == nil ->
        {:error, "Status code not available"}

      operator == "equals" ->
        evaluate_equals(actual_status, expected_value)

      operator == "not_equals" ->
        evaluate_not_equals(actual_status, expected_value)

      operator == "one_of" ->
        evaluate_one_of(actual_status, expected_value)

      operator == "in_range" ->
        evaluate_in_range(actual_status, expected_value)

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
    ["equals", "not_equals", "one_of", "in_range"]
  end

  @impl true
  def type_label do
    "Status Code"
  end

  @impl true
  def type_description do
    "Validates the HTTP status code of the response"
  end

  # Private evaluation functions

  defp evaluate_equals(actual, expected) do
    # Normalize expected to integer for comparison
    normalized_expected = normalize_to_integer(expected)

    if actual == normalized_expected do
      {:ok, %{actual: actual, expected: normalized_expected, passed: true}}
    else
      {:error, "Expected status code #{normalized_expected}, got #{actual}"}
    end
  end

  defp evaluate_not_equals(actual, expected) do
    # Normalize expected to integer for comparison
    normalized_expected = normalize_to_integer(expected)

    if actual != normalized_expected do
      {:ok, %{actual: actual, expected: "not #{normalized_expected}", passed: true}}
    else
      {:error, "Status code should not be #{actual}"}
    end
  end

  # Normalize value to integer (handles string inputs from JSON)
  defp normalize_to_integer(value) when is_integer(value), do: value

  defp normalize_to_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> value
    end
  end

  defp normalize_to_integer(value), do: value

  defp evaluate_one_of(actual, expected_list) when is_list(expected_list) do
    # Normalize list to integers
    normalized_list =
      Enum.map(expected_list, fn
        val when is_integer(val) -> val
        val when is_binary(val) -> String.to_integer(val)
        val -> val
      end)

    if actual in normalized_list do
      {:ok, %{actual: actual, expected: "one of #{inspect(normalized_list)}", passed: true}}
    else
      {:error, "Expected status code to be one of #{inspect(normalized_list)}, got #{actual}"}
    end
  end

  defp evaluate_one_of(actual, _expected) do
    {:error, "one_of operator requires a list value, got status #{actual}"}
  end

  defp evaluate_in_range(actual, range) when is_binary(range) do
    # Parse string format "200-299"
    case String.split(range, "-") do
      [min_str, max_str] ->
        case {Integer.parse(min_str), Integer.parse(max_str)} do
          {{min, ""}, {max, ""}} ->
            evaluate_in_range(actual, [min, max])

          _ ->
            {:error, "Invalid range format '#{range}', expected format: '200-299'"}
        end

      _ ->
        {:error, "Invalid range format '#{range}', expected format: '200-299'"}
    end
  end

  defp evaluate_in_range(actual, [min, max]) when is_integer(min) and is_integer(max) do
    if actual >= min and actual <= max do
      {:ok, %{actual: actual, expected: "#{min}-#{max}", passed: true}}
    else
      {:error, "Expected status code in range #{min}-#{max}, got #{actual}"}
    end
  end

  defp evaluate_in_range(actual, _range) do
    {:error,
     "in_range operator requires [min, max] list or 'min-max' string, got status #{actual}"}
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
    operator = Map.get(config, "operator")

    cond do
      value == nil ->
        {:error, "value is required"}

      operator == "in_range" ->
        validate_range_value(value)

      operator == "one_of" ->
        validate_one_of_value(value)

      operator in ["equals", "not_equals"] ->
        validate_single_value(value)

      true ->
        {:ok, value}
    end
  end

  defp validate_single_value(value) when is_integer(value) do
    if value >= 100 and value <= 599 do
      {:ok, value}
    else
      {:error, "status code must be between 100 and 599"}
    end
  end

  defp validate_single_value(_value) do
    {:error, "value must be an integer"}
  end

  defp validate_one_of_value(value) when is_list(value) do
    if Enum.all?(value, fn v ->
         (is_integer(v) or is_binary(v)) and
           case v do
             i when is_integer(i) ->
               i >= 100 and i <= 599

             s when is_binary(s) ->
               case Integer.parse(s) do
                 {i, ""} -> i >= 100 and i <= 599
                 _ -> false
               end

             _ ->
               false
           end
       end) do
      {:ok, value}
    else
      {:error, "all values in one_of list must be valid status codes (100-599)"}
    end
  end

  defp validate_one_of_value(_value) do
    {:error, "one_of operator requires a list of status codes"}
  end

  defp validate_range_value(value) when is_binary(value) do
    # Parse string format "200-299"
    case String.split(value, "-") do
      [min_str, max_str] ->
        case {Integer.parse(min_str), Integer.parse(max_str)} do
          {{min, ""}, {max, ""}} ->
            validate_range_value([min, max])

          _ ->
            {:error, "invalid range format '#{value}', expected format: '200-299'"}
        end

      _ ->
        {:error, "invalid range format '#{value}', expected format: '200-299'"}
    end
  end

  defp validate_range_value([min, max])
       when is_integer(min) and is_integer(max) do
    cond do
      min < 100 or max > 599 ->
        {:error, "range values must be between 100 and 599"}

      min > max ->
        {:error, "range minimum must be less than or equal to maximum"}

      true ->
        {:ok, [min, max]}
    end
  end

  defp validate_range_value(value) when is_list(value) do
    {:error, "range must have exactly two elements [min, max]"}
  end

  defp validate_range_value(_value) do
    {:error, "in_range operator requires a list [min, max] or string 'min-max'"}
  end
end
