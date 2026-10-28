defmodule AlterneraProxy.Testing.Assertions.Assertion do
  @moduledoc """
  Behavior for assertion evaluators.

  Each assertion type implements this behavior to define how it evaluates
  requests and responses. Assertions are used to validate that requests/responses
  meet specific criteria without modifying the actual response sent to the client.

  ## Example Assertion Types

  - ResponseTimeAssertion: Validates response time is within limits
  - StatusCodeAssertion: Validates HTTP status codes
  - ResponseHeaderAssertion: Validates response header values
  - JsonPathAssertion: Validates JSON response body structure
  - BodyRegexAssertion: Validates response body matches patterns

  ## Assertion Configuration

  Each assertion is represented as a map with the following structure:

      %{
        "id" => "unique-uuid",
        "type" => "response_time",
        "operator" => "less_than",
        "value" => 500,
        "enabled" => true,
        "description" => "Response should be under 500ms"
      }

  The specific fields depend on the assertion type.
  """

  @typedoc "Configuration map for an assertion"
  @type assertion_config :: map()

  @typedoc "Request data including method, headers, body, etc."
  @type request :: map()

  @typedoc "Response data including status, headers, body, response_time_us, etc."
  @type response :: map() | nil

  @typedoc "Evaluation result with success details or error message"
  @type result :: {:ok, map()} | {:error, String.t()}

  @doc """
  Evaluates the assertion against the request and response.

  Returns `{:ok, result_map}` if the assertion passes, where result_map contains
  details about what was validated (e.g., actual vs expected values).

  Returns `{:error, reason}` if the assertion fails, where reason is a human-readable
  error message explaining why it failed.

  ## Parameters

  - `config` - The assertion configuration map
  - `request` - The request data map
  - `response` - The response data map (may be nil for request-only assertions)

  ## Examples

      # Response time assertion passes
      iex> evaluate(%{"operator" => "less_than", "value" => 500}, %{}, %{response_time_us: 250})
      {:ok, %{actual: 250, expected: "< 500ms", passed: true}}

      # Response time assertion fails
      iex> evaluate(%{"operator" => "less_than", "value" => 100}, %{}, %{response_time_us: 250})
      {:error, "Response time 250ms exceeds limit 100ms"}
  """
  @callback evaluate(config :: assertion_config, request :: request, response :: response) ::
              result

  @doc """
  Validates the assertion configuration.

  Checks that the configuration has all required fields and valid values.
  This is called when creating or updating tests to ensure the assertion
  configuration is valid before saving.

  Returns `:ok` if the configuration is valid.
  Returns `{:error, reason}` if the configuration is invalid.

  ## Examples

      # Valid configuration
      iex> validate_config(%{"operator" => "less_than", "value" => 500})
      :ok

      # Invalid configuration - missing value
      iex> validate_config(%{"operator" => "less_than"})
      {:error, "value is required"}
  """
  @callback validate_config(config :: assertion_config) :: :ok | {:error, String.t()}

  @doc """
  Returns a list of supported operators for this assertion type.

  This is used by the UI to populate the operator selector.

  ## Examples

      iex> supported_operators()
      ["less_than", "less_than_or_equal", "greater_than", "greater_than_or_equal"]
  """
  @callback supported_operators() :: [String.t()]

  @doc """
  Returns the human-readable label for this assertion type.

  Used in the UI to display the assertion type to users.

  ## Examples

      iex> type_label()
      "Response Time"
  """
  @callback type_label() :: String.t()

  @doc """
  Returns the description of what this assertion validates.

  Used in the UI to help users understand what the assertion does.

  ## Examples

      iex> type_description()
      "Validates that the response time is within specified limits"
  """
  @callback type_description() :: String.t()

  @optional_callbacks [supported_operators: 0, type_label: 0, type_description: 0]
end
