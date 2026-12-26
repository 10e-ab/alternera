defmodule Alternera.Testing.Review.Assertions do
  @moduledoc """
  The pure part of accepting a failed execution into a test's assertions: which
  failing assertions can be settled and with what edit, and how an edit is
  applied to an assertions list. Shared by the failure review on the Tests page
  and the MCP review tools; the writes live in `Alternera.Testing.Review`.
  """

  alias Alternera.Testing.AssertionHelpers
  alias Alternera.Testing.TestDisplayMasking

  @presence_operators ~w(is_empty not_empty)

  @doc """
  Failing assertions of `execution` that can be settled, each with the edit
  that settles it: a new expected value, or - for an emptiness check, where
  there is no value to copy - the opposite operator, since the observation is
  exactly what the assertion said would not happen. An observed value that was
  redacted before it was stored settles nothing (`redacted_failures/1`): the
  marker would become the expected value.
  """
  @spec acceptable(map() | nil) :: [{String.t(), {:value, term()} | {:operator, String.t()}}]
  def acceptable(nil), do: []

  def acceptable(execution) do
    execution
    |> failures()
    |> Enum.flat_map(fn item ->
      id = item["assertion_id"] || item[:assertion_id]
      operator = item["operator"] || item[:operator]
      actual = item["actual"] || item[:actual]

      cond do
        is_nil(id) -> []
        operator in @presence_operators -> [{id, {:operator, flip_presence(operator)}}]
        is_nil(actual) or TestDisplayMasking.redacted_actual?(actual) -> []
        true -> [{id, {:value, actual}}]
      end
    end)
  end

  @doc """
  The ids of the failing assertions of `execution` whose observed value was
  redacted before it was stored. They are settled by editing the test.
  """
  @spec redacted_failures(map() | nil) :: [String.t()]
  def redacted_failures(nil), do: []

  def redacted_failures(execution) do
    for item <- failures(execution),
        id = item["assertion_id"] || item[:assertion_id],
        (item["operator"] || item[:operator]) not in @presence_operators,
        TestDisplayMasking.redacted_actual?(item["actual"] || item[:actual]),
        do: id
  end

  defp failures(execution) do
    execution
    |> result_list()
    |> Enum.reject(&(&1["passed"] == true or &1[:passed] == true))
  end

  @doc "Applies one edit from `acceptable/1` to the assertions list."
  def apply_edit(assertions, id, {:value, value}),
    do: AssertionHelpers.update_assertion_value(assertions, id, value)

  def apply_edit(assertions, id, {:operator, operator}),
    do: AssertionHelpers.update_assertion_operator(assertions, id, operator)

  def presence_operator?(operator), do: operator in @presence_operators

  def flip_presence("is_empty"), do: "not_empty"
  def flip_presence("not_empty"), do: "is_empty"
  def flip_presence(operator), do: operator

  @doc """
  Assertion results are stored either as a bare list or wrapped in a summary
  map, and with string or atom keys depending on the writer. Includes
  assertions nested in groups.
  """
  def result_list(%{assertion_results: results}), do: result_list(results)
  def result_list(nil), do: []
  def result_list(results) when is_list(results), do: results

  def result_list(results) when is_map(results),
    do: AssertionHelpers.flatten_assertion_results(results)

  def result_list(_results), do: []
end
