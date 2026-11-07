defmodule AlterneraProxy.Testing.Assertions.ResponseHeaderAssertion do
  @moduledoc """
  Asserts that response headers meet specified criteria.

  This assertion validates HTTP response headers, including their
  presence, absence, and values. Useful for:

  - Verifying content types
  - Checking security headers (CORS, CSP, etc.)
  - Validating cache control headers
  - Ensuring cookies are set correctly
  - Testing custom application headers

  ## Supported Operators

  - `exists`: Header must be present (value doesn't matter)
  - `not_exists`: Header must not be present
  - `equals`: Header value must exactly match
  - `contains`: Header value must contain substring
  - `matches_regex`: Header value must match regex pattern

  ## Configuration Examples

      # Check header exists
      %{
        "type" => "response_header",
        "operator" => "exists",
        "header_name" => "content-type",
        "description" => "Response must have content-type"
      }

      # Check exact value
      %{
        "type" => "response_header",
        "operator" => "equals",
        "header_name" => "content-type",
        "value" => "application/json",
        "description" => "Must return JSON"
      }

      # Check substring
      %{
        "type" => "response_header",
        "operator" => "contains",
        "header_name" => "content-type",
        "value" => "json",
        "description" => "Content type contains json"
      }

      # Check regex pattern
      %{
        "type" => "response_header",
        "operator" => "matches_regex",
        "header_name" => "set-cookie",
        "value" => "session=[a-f0-9]+",
        "description" => "Cookie has valid session ID"
      }

  ## Header Name

  Header names are case-insensitive (as per HTTP spec).
  "Content-Type", "content-type", and "CONTENT-TYPE" are all equivalent.

  ## Value Matching

  - For multi-value headers (e.g., Set-Cookie), the first value is checked
  - Value matching is case-sensitive (except for exists/not_exists)
  - Regex patterns follow Elixir's Regex module syntax
  """

  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  alias AlterneraProxy.RegexCache

  @impl true
  def evaluate(config, _request, response) do
    headers = Map.get(response, :headers, %{})
    header_name = Map.get(config, "header_name")
    operator = Map.get(config, "operator", "exists")
    expected_value = Map.get(config, "value")

    with :ok <- validate_header_name_present(header_name),
         :ok <- validate_headers_available(headers, operator) do
      dispatch_evaluation(operator, headers, header_name, expected_value)
    end
  end

  defp validate_header_name_present(nil),
    do: {:error, "Configuration error: header_name is required"}

  defp validate_header_name_present(""),
    do: {:error, "Configuration error: header_name is required"}

  defp validate_header_name_present(_), do: :ok

  # An empty set of headers lacks every header: not_exists holds on it (a
  # pipeline that removes a response's only header leaves one).
  defp validate_headers_available(headers, "not_exists") when headers == %{}, do: :ok

  defp validate_headers_available(headers, _operator) when headers == %{},
    do: {:error, "Response headers not available"}

  defp validate_headers_available(nil, _operator),
    do: {:error, "Response headers not available"}

  defp validate_headers_available(_headers, _operator), do: :ok

  defp dispatch_evaluation("exists", headers, header_name, _value),
    do: evaluate_exists(headers, header_name)

  defp dispatch_evaluation("not_exists", headers, header_name, _value),
    do: evaluate_not_exists(headers, header_name)

  defp dispatch_evaluation("equals", headers, header_name, value),
    do: evaluate_equals(headers, header_name, value)

  defp dispatch_evaluation("contains", headers, header_name, value),
    do: evaluate_contains(headers, header_name, value)

  defp dispatch_evaluation("matches_regex", headers, header_name, value),
    do: evaluate_matches_regex(headers, header_name, value)

  defp dispatch_evaluation(operator, _headers, _header_name, _value),
    do: {:error, "Unknown operator: #{operator}"}

  @impl true
  def validate_config(config) do
    with {:ok, _} <- validate_operator(config),
         {:ok, _} <- validate_header_name(config),
         {:ok, _} <- validate_value_if_required(config) do
      :ok
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def supported_operators do
    ["exists", "not_exists", "equals", "contains", "matches_regex"]
  end

  @impl true
  def type_label do
    "Response Header"
  end

  @impl true
  def type_description do
    "Validates response header presence and values"
  end

  # Private evaluation functions

  defp evaluate_exists(headers, header_name) do
    if find_header(headers, header_name) do
      {:ok, %{header: header_name, exists: true, passed: true}}
    else
      {:error, "Header '#{header_name}' not found in response"}
    end
  end

  defp evaluate_not_exists(headers, header_name) do
    if find_header(headers, header_name) do
      {:error, "Header '#{header_name}' should not exist but was found"}
    else
      {:ok, %{header: header_name, exists: false, passed: true}}
    end
  end

  defp evaluate_equals(headers, header_name, expected_value) do
    case get_header_value(headers, header_name) do
      nil ->
        {:error, "Header '#{header_name}' not found in response"}

      actual_value ->
        if actual_value == expected_value do
          {:ok,
           %{header: header_name, actual: actual_value, expected: expected_value, passed: true}}
        else
          {:error, "Header '#{header_name}' expected '#{expected_value}', got '#{actual_value}'"}
        end
    end
  end

  defp evaluate_contains(headers, header_name, substring) do
    case get_header_value(headers, header_name) do
      nil ->
        {:error, "Header '#{header_name}' not found in response"}

      actual_value ->
        if String.contains?(actual_value, substring) do
          {:ok,
           %{
             header: header_name,
             actual: actual_value,
             contains: substring,
             passed: true
           }}
        else
          {:error,
           "Header '#{header_name}' value '#{actual_value}' does not contain '#{substring}'"}
        end
    end
  end

  defp evaluate_matches_regex(headers, header_name, pattern) do
    case get_header_value(headers, header_name) do
      nil ->
        {:error, "Header '#{header_name}' not found in response"}

      actual_value ->
        case Regex.compile(pattern) do
          {:ok, regex} ->
            if RegexCache.match_compiled?(regex, actual_value) do
              {:ok,
               %{
                 header: header_name,
                 actual: actual_value,
                 pattern: pattern,
                 passed: true
               }}
            else
              {:error,
               "Header '#{header_name}' value '#{actual_value}' does not match pattern '#{pattern}'"}
            end

          {:error, _reason} ->
            {:error, "Invalid regex pattern: '#{pattern}'"}
        end
    end
  end

  # Helper to find a header (case-insensitive)
  defp find_header(headers, header_name) do
    normalized_name = String.downcase(header_name)

    Enum.find(headers, fn {key, _value} ->
      String.downcase(to_string(key)) == normalized_name
    end)
  end

  # Helper to get header value (case-insensitive header name lookup)
  defp get_header_value(headers, header_name) do
    case find_header(headers, header_name) do
      {_key, value} when is_list(value) ->
        # For multi-value headers, take the first value
        List.first(value)

      {_key, value} when is_binary(value) ->
        value

      nil ->
        nil
    end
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

  defp validate_header_name(config) do
    header_name = Map.get(config, "header_name")

    cond do
      header_name == nil ->
        {:error, "header_name is required"}

      not is_binary(header_name) ->
        {:error, "header_name must be a string"}

      String.trim(header_name) == "" ->
        {:error, "header_name cannot be empty"}

      true ->
        {:ok, header_name}
    end
  end

  defp validate_value_if_required(config) do
    operator = Map.get(config, "operator")
    value = Map.get(config, "value")

    # exists and not_exists don't require a value
    if operator in ["exists", "not_exists"] do
      {:ok, :not_required}
    else
      # Other operators require a value
      cond do
        value == nil ->
          {:error, "value is required for operator '#{operator}'"}

        not is_binary(value) ->
          {:error, "value must be a string"}

        String.trim(value) == "" ->
          {:error, "value cannot be empty"}

        true ->
          {:ok, value}
      end
    end
  end
end
