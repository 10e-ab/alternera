defmodule AlterneraProxy.Testing.Assertions.RequestQueryAssertion do
  @moduledoc """
  Asserts that request query parameters meet specified criteria.

  This assertion validates URL query parameters before returning a mock response.
  Useful for:

  - Validating required query parameters are present
  - Checking parameter values match expected patterns
  - Ensuring certain parameters are not present
  - Validating API versioning parameters

  ## Supported Operators

  - `exists`: Parameter must be present (value doesn't matter)
  - `absent`: Parameter must not be present
  - `equals`: Parameter value must exactly match
  - `contains`: Parameter value must contain substring

  ## Configuration Examples

      # Check parameter exists
      %{
        "type" => "request_query",
        "operator" => "exists",
        "param_name" => "api_key",
        "description" => "API key parameter required"
      }

      # Check exact value
      %{
        "type" => "request_query",
        "operator" => "equals",
        "param_name" => "version",
        "value" => "v2",
        "description" => "API version must be v2"
      }

      # Check parameter contains value
      %{
        "type" => "request_query",
        "operator" => "contains",
        "param_name" => "filter",
        "value" => "active",
        "description" => "Filter includes active"
      }

      # Check parameter is absent
      %{
        "type" => "request_query",
        "operator" => "absent",
        "param_name" => "debug",
        "description" => "Debug mode not allowed"
      }

  ## Parameter Names

  Parameter names are case-sensitive.
  "apiKey" and "apikey" are different parameters.

  ## Multi-Value Parameters

  For parameters with multiple values (e.g., ?tag=red&tag=blue),
  the first value is checked.
  """

  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  # The assertion builder and the response_* evaluators spell the negated
  # presence check "not_exists"; this module historically used "absent".
  # Both are accepted so assertions stored under either keep evaluating.
  @impl true
  def evaluate(config, request, _response) do
    query_params = get_query_params(request)
    param_name = Map.get(config, "param_name")
    operator = normalize_operator(Map.get(config, "operator", "exists"))
    expected_value = Map.get(config, "value")

    cond do
      is_nil(param_name) ->
        {:error, "param_name is required"}

      operator == "exists" ->
        check_exists(query_params, param_name)

      operator == "absent" ->
        check_absent(query_params, param_name)

      operator == "equals" ->
        check_equals(query_params, param_name, expected_value)

      operator == "contains" ->
        check_contains(query_params, param_name, expected_value)

      true ->
        {:error, "Unknown operator: #{operator}"}
    end
  end

  defp normalize_operator("not_exists"), do: "absent"
  defp normalize_operator(operator), do: operator

  # Check if parameter exists
  defp check_exists(query_params, param_name) do
    case get_param_value(query_params, param_name) do
      nil ->
        {:error, "Query parameter '#{param_name}' is not present"}

      _value ->
        {:ok, "Query parameter '#{param_name}' is present"}
    end
  end

  # Check if parameter is absent
  defp check_absent(query_params, param_name) do
    case get_param_value(query_params, param_name) do
      nil ->
        {:ok, "Query parameter '#{param_name}' is absent"}

      value ->
        {:error, "Query parameter '#{param_name}' should not be present but has value: #{value}"}
    end
  end

  # Check if parameter value equals expected
  defp check_equals(query_params, param_name, expected_value) when is_binary(expected_value) do
    case get_param_value(query_params, param_name) do
      nil ->
        {:error, "Query parameter '#{param_name}' is not present"}

      actual_value when actual_value == expected_value ->
        {:ok, "Query parameter '#{param_name}' equals '#{expected_value}'"}

      actual_value ->
        {:error,
         "Query parameter '#{param_name}' has value '#{actual_value}' but expected '#{expected_value}'"}
    end
  end

  defp check_equals(_query_params, param_name, _expected_value) do
    {:error, "Query parameter '#{param_name}' requires a value for 'equals' operator"}
  end

  # Check if parameter value contains substring
  defp check_contains(query_params, param_name, substring) when is_binary(substring) do
    case get_param_value(query_params, param_name) do
      nil ->
        {:error, "Query parameter '#{param_name}' is not present"}

      actual_value when is_binary(actual_value) ->
        if String.contains?(actual_value, substring) do
          {:ok, "Query parameter '#{param_name}' contains '#{substring}'"}
        else
          {:error,
           "Query parameter '#{param_name}' value '#{actual_value}' does not contain '#{substring}'"}
        end

      actual_value ->
        {:error,
         "Query parameter '#{param_name}' value '#{inspect(actual_value)}' is not a string"}
    end
  end

  defp check_contains(_query_params, param_name, _substring) do
    {:error, "Query parameter '#{param_name}' requires a value for 'contains' operator"}
  end

  # Get parameter value from query params map
  # Handles both string and list values (for multi-value params)
  defp get_param_value(query_params, param_name) when is_map(query_params) do
    case Map.get(query_params, param_name) do
      nil ->
        nil

      value when is_binary(value) ->
        value

      values when is_list(values) and values != [] ->
        List.first(values)

      _other ->
        nil
    end
  end

  defp get_param_value(_query_params, _param_name), do: nil

  @impl true
  def validate_config(_config), do: :ok

  # Get query params from request, falling back to parsing :query_string
  defp get_query_params(request) do
    case Map.get(request, :query_params, %{}) do
      params when is_map(params) and map_size(params) > 0 ->
        params

      _ ->
        case Map.get(request, :query_string, "") do
          qs when is_binary(qs) and qs != "" -> URI.decode_query(qs)
          _ -> %{}
        end
    end
  end

  @impl true
  def supported_operators, do: ["exists", "not_exists", "absent", "equals", "contains"]
end
