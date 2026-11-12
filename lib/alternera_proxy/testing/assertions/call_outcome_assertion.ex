defmodule AlterneraProxy.Testing.Assertions.CallOutcomeAssertion do
  @moduledoc """
  Asserts how a call test's call ended (`Pipelines.TestRun`'s observed
  `call`): `returned` (a Return's value, else the last producing step's
  output), `answered` (a step of it answered the request itself) or
  `failed`, with the error's type when it failed. A failure is a result
  like any other: refusing what it is passed can be a pipeline's
  contract. The run puts it on the response as `:call`.

      %{"type" => "call_outcome", "operator" => "equals",
        "value" => "failed", "error_type" => "input_error"}
  """

  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  @outcomes ~w(returned answered failed)

  @impl true
  def evaluate(config, _request, response) do
    expected = Map.get(config, "value")
    expected_type = Map.get(config, "error_type")

    case Map.get(response || %{}, :call) do
      %{outcome: outcome} = call ->
        type = get_in(call, [:error, :type])

        if to_string(outcome) == expected and
             (expected != "failed" or expected_type in [nil, ""] or
                to_string(type) == expected_type),
           do: {:ok, %{actual: shown(call)}},
           else:
             {:error,
              %{
                reason: "#{shown(call)}, expected #{shown_expected(expected, expected_type)}",
                expected: shown_expected(expected, expected_type),
                actual: shown(call)
              }}

      _none ->
        {:error, "the test made no call, expected #{shown_expected(expected, expected_type)}"}
    end
  end

  defp shown(%{outcome: :failed} = call) do
    case call.error do
      %{type: type, message: message} when is_binary(type) -> "failed (#{type}): #{message}"
      _none -> "failed"
    end
  end

  defp shown(%{outcome: outcome}), do: to_string(outcome)

  defp shown_expected("failed", type) when is_binary(type) and type != "", do: "failed (#{type})"
  defp shown_expected(outcome, _type), do: to_string(outcome)

  @impl true
  def validate_config(%{"value" => outcome}) when outcome in @outcomes, do: :ok

  def validate_config(_config),
    do: {:error, "value (the outcome: returned, answered or failed) is required"}

  @doc "The outcomes a call can have."
  @spec outcomes() :: [String.t()]
  def outcomes, do: @outcomes

  @impl true
  def supported_operators, do: ["equals"]

  @impl true
  def type_label, do: "Call outcome"

  @impl true
  def type_description,
    do: "Validates how the call ended: returned, answered the request, or failed"
end
