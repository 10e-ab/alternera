defmodule AlterneraProxy.Testing.Assertions.RequestHeaderAssertion do
  @moduledoc """
  Asserts that request headers meet specified criteria.

  This assertion validates HTTP request headers before returning a mock response.
  Useful for:

  - Validating authentication headers (Authorization, API keys)
  - Checking content negotiation headers (Accept, Content-Type)
  - Ensuring custom headers are present
  - Validating header values match expected patterns

  ## Supported Operators

  - `exists`: Header must be present (value doesn't matter)
  - `absent`: Header must not be present
  - `equals`: Header value must exactly match
  - `contains`: Header value must contain substring
  - `matches`: Header value must match regex pattern

  ## Configuration Examples

      # Check authentication header exists
      %{
        "type" => "request_header",
        "operator" => "exists",
        "header_name" => "authorization",
        "description" => "Request must have authorization header"
      }

      # Check exact value
      %{
        "type" => "request_header",
        "operator" => "equals",
        "header_name" => "content-type",
        "value" => "application/json",
        "description" => "Must send JSON"
      }

      # Check Bearer token pattern
      %{
        "type" => "request_header",
        "operator" => "matches",
        "header_name" => "authorization",
        "value" => "Bearer [A-Za-z0-9\\-._~+/]+",
        "description" => "Valid Bearer token format"
      }

      # Check header is absent
      %{
        "type" => "request_header",
        "operator" => "absent",
        "header_name" => "x-deprecated-header",
        "description" => "Deprecated header should not be used"
      }

  ## Header Name

  Header names are case-insensitive (as per HTTP spec).
  "Authorization", "authorization", and "AUTHORIZATION" are all equivalent.

  ## Value Matching

  - For multi-value headers, the first value is checked
  - Value matching is case-sensitive (except for exists/absent)
  - Regex patterns follow Elixir's Regex module syntax
  """

  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  alias AlterneraProxy.RegexCache

  # The assertion builder and the response_* evaluators spell the negated
  # presence check "not_exists" and the regex check "matches_regex"; this
  # module historically used "absent" and "matches". Both spellings are
  # accepted so assertions stored under either keep evaluating.
  @impl true
  def evaluate(config, request, _response) do
    headers = Map.get(request, :headers, %{})
    header_name = Map.get(config, "header_name")
    operator = normalize_operator(Map.get(config, "operator", "exists"))
    expected_value = Map.get(config, "value")

    cond do
      is_nil(header_name) ->
        {:error, "header_name is required"}

      operator == "exists" ->
        check_exists(headers, header_name)

      operator == "absent" ->
        check_absent(headers, header_name)

      operator == "equals" ->
        check_equals(headers, header_name, expected_value)

      operator == "contains" ->
        check_contains(headers, header_name, expected_value)

      operator == "matches" ->
        check_matches(headers, header_name, expected_value)

      true ->
        {:error, "Unknown operator: #{operator}"}
    end
  end

  defp normalize_operator("not_exists"), do: "absent"
  defp normalize_operator("matches_regex"), do: "matches"
  defp normalize_operator(operator), do: operator

  # Check if header exists
  defp check_exists(headers, header_name) do
    case find_header(headers, header_name) do
      {_name, _value} ->
        {:ok, "Header '#{header_name}' is present"}

      nil ->
        {:error, "Header '#{header_name}' is not present"}
    end
  end

  # Check if header is absent
  defp check_absent(headers, header_name) do
    case find_header(headers, header_name) do
      nil ->
        {:ok, "Header '#{header_name}' is absent"}

      {_name, value} ->
        {:error, "Header '#{header_name}' should not be present but has value: #{value}"}
    end
  end

  # Check if header value equals expected
  defp check_equals(headers, header_name, expected_value) when is_binary(expected_value) do
    case find_header(headers, header_name) do
      {_name, actual_value} when actual_value == expected_value ->
        {:ok, "Header '#{header_name}' equals '#{expected_value}'"}

      {_name, actual_value} ->
        {:error,
         "Header '#{header_name}' has value '#{actual_value}' but expected '#{expected_value}'"}

      nil ->
        {:error, "Header '#{header_name}' is not present"}
    end
  end

  defp check_equals(_headers, header_name, _expected_value) do
    {:error, "Header '#{header_name}' requires a value for 'equals' operator"}
  end

  # Check if header value contains substring
  defp check_contains(headers, header_name, substring) when is_binary(substring) do
    case find_header(headers, header_name) do
      {_name, actual_value} ->
        if String.contains?(actual_value, substring) do
          {:ok, "Header '#{header_name}' contains '#{substring}'"}
        else
          {:error,
           "Header '#{header_name}' value '#{actual_value}' does not contain '#{substring}'"}
        end

      nil ->
        {:error, "Header '#{header_name}' is not present"}
    end
  end

  defp check_contains(_headers, header_name, _substring) do
    {:error, "Header '#{header_name}' requires a value for 'contains' operator"}
  end

  # Check if header value matches regex pattern
  defp check_matches(headers, header_name, pattern) when is_binary(pattern) do
    case find_header(headers, header_name) do
      {_name, actual_value} ->
        case Regex.compile(pattern) do
          {:ok, regex} ->
            if RegexCache.match_compiled?(regex, actual_value) do
              {:ok, "Header '#{header_name}' matches pattern '#{pattern}'"}
            else
              {:error,
               "Header '#{header_name}' value '#{actual_value}' does not match pattern '#{pattern}'"}
            end

          {:error, reason} ->
            {:error, "Invalid regex pattern '#{pattern}': #{inspect(reason)}"}
        end

      nil ->
        {:error, "Header '#{header_name}' is not present"}
    end
  end

  defp check_matches(_headers, header_name, _pattern) do
    {:error, "Header '#{header_name}' requires a value for 'matches' operator"}
  end

  # Find header by name (case-insensitive)
  defp find_header(headers, header_name) when is_map(headers) do
    normalized_name = String.downcase(header_name)

    Enum.find_value(headers, fn
      {name, value} when is_binary(name) and is_binary(value) ->
        if String.downcase(name) == normalized_name, do: {name, value}, else: nil

      {name, values} when is_binary(name) and is_list(values) ->
        # For multi-value headers, take the first value
        if String.downcase(name) == normalized_name and values != [] do
          {name, List.first(values)}
        else
          nil
        end

      _ ->
        nil
    end)
  end

  defp find_header(_headers, _header_name), do: nil

  @impl true
  def validate_config(_config), do: :ok

  @impl true
  def supported_operators,
    do: ["exists", "not_exists", "absent", "equals", "contains", "matches_regex", "matches"]
end
