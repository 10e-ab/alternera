defmodule ReactiveProxyWeb.Tests.AssertionHelpers do
  @moduledoc false

  @doc """
  Update an assertion's expected value by id.
  """
  def update_assertion_value(assertions, assertion_id, new_value),
    do: update_assertion(assertions, assertion_id, &Map.put(&1, "value", new_value))

  @doc """
  Replace the operator on an assertion by id.

  Used to accept a failing emptiness check: the observation contradicts the
  assertion, so the fix is the opposite operator rather than a new value.
  """
  def update_assertion_operator(assertions, assertion_id, operator),
    do: update_assertion(assertions, assertion_id, &Map.put(&1, "operator", operator))

  @doc """
  Enable the normalize_json flag on an assertion by id.
  """
  def enable_normalize_json_on_assertion(assertions, assertion_id),
    do: update_assertion(assertions, assertion_id, &Map.put(&1, "normalize_json", true))

  @doc """
  Find an assertion by its id anywhere in an assertions structure.
  """
  def find_assertion_by_id(assertions, assertion_id) do
    reduce_assertions(assertions, nil, fn node, acc ->
      if is_nil(acc) and Map.get(node, "id") == assertion_id, do: node, else: acc
    end)
  end

  # Assertions nest in more than one way: a spy keeps them at the top level,
  # a mock parks its request assertions under "request", and either can nest
  # further under "groups". Walking every map instead of the two known keys is
  # what keeps "Assertion not found in test" from firing on a shape that is
  # perfectly valid.
  defp update_assertion(node, assertion_id, fun) when is_map(node) do
    if Map.get(node, "id") == assertion_id do
      fun.(node)
    else
      Map.new(node, fn {key, value} -> {key, update_assertion(value, assertion_id, fun)} end)
    end
  end

  defp update_assertion(list, assertion_id, fun) when is_list(list),
    do: Enum.map(list, &update_assertion(&1, assertion_id, fun))

  defp update_assertion(other, _assertion_id, _fun), do: other

  defp reduce_assertions(node, acc, fun) when is_map(node) do
    Enum.reduce(node, fun.(node, acc), fn {_key, value}, inner ->
      reduce_assertions(value, inner, fun)
    end)
  end

  defp reduce_assertions(list, acc, fun) when is_list(list),
    do: Enum.reduce(list, acc, &reduce_assertions(&1, &2, fun))

  defp reduce_assertions(_other, acc, _fun), do: acc

  @doc """
  Enrich assertion results with expected/actual values for old executions
  that don't have them stored. Reconstructs from test config and response snapshot.
  """
  def enrich_assertion_results(execution) do
    results = execution.assertion_results

    if is_map(results) && is_list(results["assertions"]) do
      test = execution.test
      response_snapshot = execution.response_snapshot

      enriched_assertions =
        Enum.map(results["assertions"], fn item ->
          has_expected = not is_nil(item["expected"])
          has_actual = not is_nil(item["actual"])
          passed = item["passed"] == true

          if passed || (has_expected && has_actual) do
            item
          else
            item
            |> maybe_add_expected(test)
            |> maybe_add_actual(item["assertion_type"], response_snapshot, execution)
          end
        end)

      enriched_results = Map.put(results, "assertions", enriched_assertions)
      Map.put(execution, :assertion_results, enriched_results)
    else
      execution
    end
  end

  # Private helpers for enrich_assertion_results

  defp maybe_add_expected(%{"expected" => expected} = item, _test) when not is_nil(expected),
    do: item

  defp maybe_add_expected(item, nil), do: item

  defp maybe_add_expected(item, test) do
    assertion_id = item["assertion_id"]
    test_assertions = test.assertions

    if assertion_id && is_map(test_assertions) do
      case find_assertion_by_id(test_assertions, assertion_id) do
        nil -> item
        found -> Map.put(item, "expected", found["value"] || found["expected_value"])
      end
    else
      item
    end
  end

  defp maybe_add_actual(%{"actual" => actual} = item, _type, _rs, _exec) when not is_nil(actual),
    do: item

  defp maybe_add_actual(item, "response_body", response_snapshot, _exec) do
    body =
      if is_map(response_snapshot) do
        response_snapshot["body"] || response_snapshot[:body]
      end

    if body, do: Map.put(item, "actual", body), else: item
  end

  defp maybe_add_actual(item, "request_body", _rs, execution) do
    request_snapshot = execution.request_snapshot

    body =
      if is_map(request_snapshot) do
        request_snapshot["body"] || request_snapshot[:body]
      end

    if body, do: Map.put(item, "actual", body), else: item
  end

  defp maybe_add_actual(item, _type, _rs, _exec), do: item
end
