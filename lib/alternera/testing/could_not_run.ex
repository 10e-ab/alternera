defmodule Alternera.Testing.CouldNotRun do
  @moduledoc """
  Why a pipeline test could not run (the outcome `:error`), in words, from
  the result's `detail`: a fresh one with atom keys (`Pipelines.TestRun`) or
  a stored one with strings.

  The words name steps, secrets and limits, never a value the run held: a
  crash says only that there was one, since its message may quote what was
  recorded. The Tests tab, which masks by the viewer, shows the message.
  """

  @doc "The reason as a clause without a full stop; nil when the detail says none that is known."
  @spec words(map() | nil) :: String.t() | nil
  def words(%{} = detail) do
    case to_string(get(detail, :reason)) do
      "no_stub_for_upstream" ->
        "the request reaches the upstream, and the test has no recorded answer from it"

      "no_stub_for_call" ->
        ordinal = if n = get(detail, :ordinal), do: " (call #{n})", else: ""
        "step #{get(detail, :step_id)} made a call#{ordinal} the test has no recorded answer for"

      "unresolved_reference" ->
        "#{get(detail, :name)} could not be resolved"

      "timeout" ->
        "the run took longer than #{get(detail, :limit_ms)} ms"

      "crash" ->
        "the run stopped on an error"

      _unknown ->
        nil
    end
  end

  def words(_none), do: nil

  @doc "`words/1` as a sentence; one that sends the reader to the test when no reason is known."
  @spec sentence(map() | nil) :: String.t()
  def sentence(detail) do
    case words(detail) do
      nil -> "The test itself could not run."
      <<first::utf8, rest::binary>> -> String.upcase(<<first::utf8>>) <> rest <> "."
    end
  end

  defp get(detail, key), do: Map.get(detail, key) || Map.get(detail, Atom.to_string(key))
end
