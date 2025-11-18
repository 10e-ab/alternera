defmodule ReactiveProxy.Testing.Assertions.RequestMethodAssertion do
  @moduledoc """
  Asserts that the HTTP request method matches specified criteria.

  This assertion validates the HTTP method of incoming requests before
  returning a mock response. Useful for:

  - Ensuring correct HTTP verb is used
  - Validating REST API contracts
  - Enforcing method restrictions

  ## Supported Operators

  - `equals`: Method must exactly match (case-insensitive)
  - `one_of`: Method must be one of the specified values

  ## Configuration Examples

      # Check exact method
      %{
        "type" => "request_method",
        "operator" => "equals",
        "value" => "POST",
        "description" => "Request must be POST"
      }

      # Check method is one of allowed values
      %{
        "type" => "request_method",
        "operator" => "one_of",
        "value" => ["GET", "HEAD"],
        "description" => "Request must be GET or HEAD"
      }

  ## Method Names

  Method names are case-insensitive.
  "GET", "get", and "Get" are all equivalent.

  Common HTTP methods: GET, POST, PUT, PATCH, DELETE, HEAD, OPTIONS, TRACE
  """

  @behaviour ReactiveProxy.Testing.Assertions.Assertion

  require Logger

  @impl true
  def evaluate(config, request, _response) do
    method = Map.get(request, :method)
    operator = Map.get(config, "operator", "equals")
    expected_value = Map.get(config, "value")

    cond do
      is_nil(method) ->
        {:error, "Request method not available"}

      operator == "equals" ->
        check_equals(method, expected_value)

      operator == "one_of" ->
        check_one_of(method, expected_value)

      true ->
        {:error, "Unknown operator: #{operator}"}
    end
  end

  # Check if method equals expected value
  defp check_equals(method, expected) when is_binary(expected) do
    normalized_method = String.upcase(to_string(method))
    normalized_expected = String.upcase(expected)

    if normalized_method == normalized_expected do
      {:ok, "Request method is #{normalized_method}"}
    else
      {:error, "Request method is #{normalized_method} but expected #{normalized_expected}"}
    end
  end

  defp check_equals(_method, _expected) do
    {:error, "Operator 'equals' requires a string value"}
  end

  # Check if method is one of allowed values
  defp check_one_of(method, allowed) when is_list(allowed) do
    normalized_method = String.upcase(to_string(method))
    normalized_allowed = Enum.map(allowed, &String.upcase(to_string(&1)))

    if normalized_method in normalized_allowed do
      {:ok, "Request method #{normalized_method} is allowed"}
    else
      {:error,
       "Request method is #{normalized_method} but must be one of: #{Enum.join(normalized_allowed, ", ")}"}
    end
  end

  defp check_one_of(_method, _allowed) do
    {:error, "Operator 'one_of' requires a list of allowed methods"}
  end

  @impl true
  def validate_config(_config), do: :ok

  @impl true
  def supported_operators, do: ["equals", "one_of"]
end
