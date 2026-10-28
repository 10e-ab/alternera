defmodule AlterneraProxy.Testing.Review.Assertions do
  @moduledoc """
  The pure part of accepting a failed execution into a test's assertions: which
  failing assertions can be settled and with what edit, and how an edit is
  applied to an assertions list. Shared by the failure review on the Tests page
  and the MCP review tools; the writes live in `AlterneraProxy.Testing.Review`.
  """

  alias AlterneraProxy.Testing.AssertionHelpers

  @presence_operators ~w(is_empty not_empty)

  @doc """
  Failing assertions of `execution` that can be settled, each with the edit
  that settles it: a new expected value, or - for an emptiness check, where
  there is no value to copy - the opposite operator, since the observation is
  exactly what the assertion said would not happen.
  """
  @spec acceptable(map() | nil) :: [{String.t(), {:value, term()} | {:operator, String.t()}}]
  def acceptable(nil), do: []

  def acceptable(execution) do
    execution
    |> result_list()
    |> Enum.reject(&(&1["passed"] == true or &1[:passed] == true))
    |> Enum.flat_map(fn item ->
      id = item["assertion_id"] || item[:assertion_id]
      operator = item["operator"] || item[:operator]
      actual = item["actual"] || item[:actual]

      cond do
        is_nil(id) -> []
        operator in @presence_operators -> [{id, {:operator, flip_presence(operator)}}]
        not is_nil(actual) -> [{id, {:value, actual}}]
        true -> []
      end
    end)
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
