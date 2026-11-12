defmodule AlterneraProxy.Testing.Assertions.CallResultAssertion do
  @moduledoc """
  Asserts what a call test's call returned (`Pipelines.TestRun`'s observed
  `call.result`: a Return's value, else the last producing step's output,
  JSON decoded when it is JSON). It is compared as a response body is
  (`ResponseBodyAssertion`'s operators, ignore rules included) over its
  JSON text: an object, a list, a number or `true` as JSON, a string as
  itself. A call that did not return has no result.

      %{"type" => "call_result", "operator" => "equals",
        "value" => "{\\"part\\":\\"42\\"}", "normalize_json" => true}
  """

  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  alias AlterneraProxy.Testing.Assertions.ResponseBodyAssertion

  @impl true
  def evaluate(config, request, response) do
    case Map.get(response || %{}, :call) do
      %{outcome: :returned, result: result} ->
        ResponseBodyAssertion.evaluate(config, request, %{response_text_body: text(result)})

      %{outcome: outcome} ->
        {:error, "the call #{outcome} and returned nothing"}

      _none ->
        {:error, "the test made no call"}
    end
  end

  @doc "A call's result as the text it is compared as."
  @spec text(term()) :: String.t()
  def text(nil), do: ""
  def text(result) when is_binary(result), do: result
  def text(result), do: Jason.encode!(result)

  @impl true
  def validate_config(config), do: ResponseBodyAssertion.validate_config(config)

  @impl true
  def supported_operators, do: ResponseBodyAssertion.supported_operators()

  @impl true
  def type_label, do: "Call result"

  @impl true
  def type_description, do: "Validates the value the call returned"
end
