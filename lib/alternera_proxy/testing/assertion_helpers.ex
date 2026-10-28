defmodule AlterneraProxy.Testing.AssertionHelpers do
  @moduledoc false

  alias AlterneraProxy.Testing.Assertions.IgnoreFields

  @doc """
  The value to store when accepting an execution's ACTUAL value into an
  assertion.

  A JSON document stays a STRING. It used to be stored decoded, which broke the
  assertion it was meant to fix: the body evaluators compare (and, for
  `normalize_json`, decode) the stored value, and a map handed to
  `Jason.decode/1` raises `ArgumentError` instead of returning an error tuple —
  the whole evaluation blew up from then on.

  Scalars are still decoded: `json_path_equals` compares against a real number
  or boolean, so keeping `"42"` a string there would make an accepted value
  fail immediately.
  """
  def accepted_assertion_value(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_map(decoded) or is_list(decoded) -> value
      {:ok, decoded} -> decoded
      {:error, _} -> value
    end
  end

  def accepted_assertion_value(value), do: value

  @doc """
  The human-readable text of an assertion failure reason.

  Evaluators may report a reason as a string or as a MAP
  (`%{reason:, expected:, actual:}` for a JSON body diff, and stored that way in
  older `test_executions` rows). Rendering a map in HEEx raises, so every render
  site goes through this.
  """
  def reason_text(reason) when is_binary(reason), do: reason

  def reason_text(reason) when is_map(reason) do
    Map.get(reason, "reason") || Map.get(reason, :reason) || inspect(reason)
  end

  def reason_text(nil), do: nil
  def reason_text(other), do: inspect(other)

  @doc """
  Every assertion in an execution's `assertion_results`, including the ones
  nested inside groups.

  `Assertions.Evaluator` returns a TREE: a group holds its own `assertions`
  plus nested `groups`, and its `passed_count`/`failed_count` count the nested
  groups as units. Reading only the top-level `assertions` list therefore shows
  fewer rows than the header counts, and a failure that happens to sit in a
  group renders nowhere at all — invisible, and unreachable by the accept and
  ignore actions, which key off `assertion_id`.

  Order is depth-first: this level's assertions, then each nested group's.
  """
  def flatten_assertion_results(results) do
    results
    |> assertion_nodes()
    |> Enum.reject(&(&1 == %{}))
  end

  defp assertion_nodes(nil), do: []

  defp assertion_nodes(results) when is_list(results), do: results

  defp assertion_nodes(results) when is_map(results) do
    own = list_at(results, "assertions", :assertions)
    nested = list_at(results, "groups", :groups)

    own ++ Enum.flat_map(nested, &assertion_nodes/1)
  end

  defp assertion_nodes(_), do: []

  defp list_at(map, string_key, atom_key) do
    cond do
      is_list(map[string_key]) -> map[string_key]
      is_list(map[atom_key]) -> map[atom_key]
      true -> []
    end
  end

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
  Add ignore-field paths to an assertion by id.

  Appends to whatever the assertion already ignores rather than replacing it —
  the existing value may have been typed and curated in the editor.
  """
  def add_ignore_fields_to_assertion(assertions, assertion_id, paths) when is_list(paths) do
    update_assertion(assertions, assertion_id, fn assertion ->
      Map.put(
        assertion,
        "ignore_fields",
        IgnoreFields.merge(Map.get(assertion, "ignore_fields"), paths)
      )
    end)
  end

  @doc """
  The paths an assertion already ignores, as a list.
  """
  def ignored_fields_for(assertions, assertion_id) do
    case find_assertion_by_id(assertions, assertion_id) do
      nil -> []
      assertion -> IgnoreFields.parse(Map.get(assertion, "ignore_fields"))
    end
  end

  @doc """
  Ignore-field paths worth offering for a failing assertion: the ones on which
  its expected and actual bodies disagree, minus anything already ignored.

  Only the body assertions strip ignored fields, and only under `equals`, so
  every other assertion offers nothing rather than a control that would not
  change the outcome.
  """
  def suggested_ignore_fields(item, already_ignored \\ []) do
    type = item["assertion_type"] || item[:assertion_type]
    operator = item["operator"] || item[:operator]

    if type in ["request_body", "response_body"] and operator in ["equals", nil] do
      expected = item["expected"] || item[:expected]
      actual = item["actual"] || item[:actual]

      expected
      |> IgnoreFields.suggest(actual)
      |> Enum.reject(&(&1 in already_ignored))
    else
      []
    end
  end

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
      enriched = enrich_group(results, execution)
      Map.put(execution, :assertion_results, enriched)
    else
      execution
    end
  end

  # Groups are enriched with the same rule as the top level, and recursively:
  # a grouped failure is rendered like any other, so it needs its expected and
  # actual reconstructed or its diff comes up empty.
  defp enrich_group(group, execution) when is_map(group) do
    test = execution.test
    response_snapshot = execution.response_snapshot

    group
    |> maybe_map_list("assertions", fn item ->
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
    |> maybe_map_list("groups", &enrich_group(&1, execution))
  end

  defp enrich_group(other, _execution), do: other

  defp maybe_map_list(map, key, fun) do
    case Map.get(map, key) do
      list when is_list(list) -> Map.put(map, key, Enum.map(list, fun))
      _ -> map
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
