defmodule ReactiveProxyWeb.Tests.AssertionHelpers do
  @moduledoc false

  @doc """
  Recursively find and update an assertion's value by its id in the assertions structure.
  """
  def update_assertion_value(nil, _assertion_id, _new_value), do: nil

  def update_assertion_value(assertions, _assertion_id, _new_value) when assertions == %{},
    do: %{}

  def update_assertion_value(assertions, assertion_id, new_value) when is_map(assertions) do
    updated_assertions =
      assertions
      |> Map.get("assertions", [])
      |> Enum.map(fn assertion ->
        if Map.get(assertion, "id") == assertion_id do
          Map.put(assertion, "value", new_value)
        else
          assertion
        end
      end)

    updated_groups =
      assertions
      |> Map.get("groups", [])
      |> Enum.map(&update_assertion_value(&1, assertion_id, new_value))

    assertions
    |> Map.put("assertions", updated_assertions)
    |> Map.put("groups", updated_groups)
  end

  def update_assertion_value(other, _assertion_id, _new_value), do: other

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

  @doc """
  Find an assertion by its id in a nested assertions structure.
  """
  def find_assertion_by_id(assertions, assertion_id) when is_map(assertions) do
    found =
      assertions
      |> Map.get("assertions", [])
      |> Enum.find(fn a -> a["id"] == assertion_id end)

    if found do
      found
    else
      assertions
      |> Map.get("groups", [])
      |> Enum.find_value(fn group -> find_assertion_by_id(group, assertion_id) end)
    end
  end

  def find_assertion_by_id(_, _), do: nil

  @doc """
  Enable normalize_json flag on a specific assertion by id.
  """
  def enable_normalize_json_on_assertion(assertions, assertion_id) when is_map(assertions) do
    updated_assertions =
      (assertions["assertions"] || [])
      |> Enum.map(fn assertion ->
        if assertion["id"] == assertion_id do
          Map.put(assertion, "normalize_json", true)
        else
          assertion
        end
      end)

    updated_groups =
      (assertions["groups"] || [])
      |> Enum.map(&enable_normalize_json_on_assertion(&1, assertion_id))

    assertions
    |> Map.put("assertions", updated_assertions)
    |> Map.put("groups", updated_groups)
  end

  def enable_normalize_json_on_assertion(other, _assertion_id), do: other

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
