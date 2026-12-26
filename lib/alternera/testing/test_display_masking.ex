defmodule Alternera.Testing.TestDisplayMasking do
  @moduledoc """
  What the tests pages show of a test, its versions and its executions to a
  viewer who may not see the tenant's recorded values
  (`Alternera.MaskingAccess`).

  A test built from a recorded exchange stores what the exchange held: a
  response header, a body, the header a condition matches on. The pages read
  the raw records, because the actions on them (accept an update, restore a
  version, re-run an assertion) work on the stored values. What is RENDERED
  passes through here first, under the viewer's scope, so a masked value is
  replaced by the mask token before it becomes part of a page. Under
  `:unmasked` every function returns what it was given.

  The rule is the one the exchange views apply: header and query-param
  values by the tenant's `mask_headers` / `mask_query_params`, text bodies
  by `mask_body_patterns` (`Alternera.Testing.TestMasking`,
  `Alternera.DataMasker`).
  """

  require Logger

  alias Alternera.DataMasker
  alias Alternera.DataRedactor
  alias Alternera.MaskingAccess
  alias Alternera.Settings.Defaults
  alias Alternera.Testing.AssertionHelpers
  alias Alternera.Testing.ExecutionRedaction
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestMasking

  @mask_value Defaults.mask_value()

  @body_result_types ["request_body", "response_body"]

  @doc "The scope `user` reads the tests of `tenant_id` under."
  @spec scope(term(), String.t() | nil) :: DataMasker.scope()
  def scope(user, tenant_id), do: MaskingAccess.scope(user, tenant_id)

  @doc "A test (or the attributes of one not saved yet) masked for display."
  @spec test(map() | nil, DataMasker.scope()) :: map() | nil
  def test(nil, _scope), do: nil
  def test(test, scope), do: TestMasking.mask(test, scope)

  @doc "A test's `conditions` or `assertions` masked for display."
  @spec typed(term(), DataMasker.scope()) :: term()
  def typed(typed, scope), do: TestMasking.mask_typed(typed, scope)

  @doc "The `changes` of a version record of a test, masked for display."
  @spec version_changes(map() | nil, DataMasker.scope()) :: map() | nil
  def version_changes(%{} = changes, scope), do: TestMasking.mask_changes(changes, scope)
  def version_changes(changes, _scope), do: changes

  @doc "Whether `version_module` is the version resource of a test."
  @spec test_versions?(module()) :: boolean()
  def test_versions?(version_module), do: version_module == Test.Version

  @doc "A text body masked for display; anything else as it is."
  @spec body(term(), DataMasker.scope()) :: term()
  def body(text, scope) when is_binary(text), do: DataMasker.mask_body(text, scope)
  def body(other, _scope), do: other

  @doc """
  The data the test editor keeps of the exchange a test is linked to (its
  `exchange_data` assign), masked for display.
  """
  @spec exchange_data(map(), DataMasker.scope()) :: map()
  def exchange_data(data, :unmasked), do: data

  def exchange_data(%{} = data, scope) do
    data
    |> update_present(:request_headers, &DataMasker.mask_headers(&1, scope))
    |> update_present(:response_headers, &DataMasker.mask_headers(&1, scope))
    |> update_present(:query_params, &DataMasker.mask_query_params(&1, scope))
    |> update_present(:request_body, &body(&1, scope))
    |> update_present(:response_body, &body(&1, scope))
  end

  defp update_present(map, key, fun) do
    case Map.fetch(map, key) do
      {:ok, value} -> Map.put(map, key, fun.(value))
      :error -> map
    end
  end

  @doc """
  The header changes of an update review (`header name => change`), masked
  for display: the old and new value of a header the tenant masks.
  """
  @spec headers_diff(term(), DataMasker.scope()) :: term()
  def headers_diff(diff, :unmasked), do: diff

  def headers_diff(%{} = diff, scope) do
    Map.new(diff, fn {name, change} ->
      if is_map(change) and TestMasking.masked_key?(:header, to_string(name), scope) do
        {name, mask_change(change)}
      else
        {name, change}
      end
    end)
  end

  def headers_diff(diff, _scope), do: diff

  defp mask_change(change) do
    Map.new(change, fn
      {key, value}
      when key in ["old", "new", "value", :old, :new, :value] and not is_nil(value) ->
        {key, @mask_value}

      pair ->
        pair
    end)
  end

  @doc """
  A unified body diff masked for display. The diff was computed on the
  stored bodies, so the patterns are applied to its text: a line that holds
  a masked span shows the token on both sides.
  """
  @spec body_diff(term(), DataMasker.scope()) :: term()
  def body_diff(diff, :unmasked), do: diff
  def body_diff(diff, scope) when is_binary(diff), do: body(diff, scope)
  def body_diff(diff, scope) when is_list(diff), do: Enum.map(diff, &body_diff(&1, scope))

  def body_diff({type, line}, scope) when is_atom(type) and is_binary(line),
    do: {type, body(line, scope)}

  def body_diff(%{} = diff, scope) when not is_struct(diff),
    do: Map.new(diff, fn {key, value} -> {key, body_diff(value, scope)} end)

  def body_diff(diff, _scope), do: diff

  @doc """
  The `assertion_results` of `execution` masked for display, in the shape
  they are stored in.

  A result of a header or query assertion names no header: the name is read
  from the test's assertion with the same id, and a result whose name cannot
  be found is masked, since it cannot be shown to be harmless. Its expected
  and actual value are replaced by the token and removed from the reason. A
  body result's expected, actual and reason pass the body patterns.
  """
  @spec assertion_results(map() | nil, DataMasker.scope()) :: term()
  def assertion_results(nil, _scope), do: nil
  def assertion_results(execution, :unmasked), do: Map.get(execution, :assertion_results)

  def assertion_results(execution, scope) do
    assertions =
      case Map.get(execution, :test) do
        %{assertions: assertions} -> assertions
        _ -> nil
      end

    mask_results(Map.get(execution, :assertion_results), assertions, scope)
  end

  defp mask_results(results, assertions, scope) when is_list(results),
    do: Enum.map(results, &mask_results(&1, assertions, scope))

  defp mask_results(%{} = node, assertions, scope) when not is_struct(node) do
    if result_item?(node) do
      mask_result(node, assertions, scope)
    else
      Map.new(node, fn {key, value} -> {key, mask_results(value, assertions, scope)} end)
    end
  end

  defp mask_results(other, _assertions, _scope), do: other

  defp result_item?(node),
    do: Map.has_key?(node, "assertion_type") or Map.has_key?(node, :assertion_type)

  defp mask_result(item, assertions, scope) do
    type = to_string(field(item, "assertion_type", :assertion_type))

    cond do
      kind = TestMasking.keyed_kind(type) ->
        if masked_result_key?(kind, item, assertions, scope),
          do: hide_result_values(item),
          else: item

      type in @body_result_types ->
        item
        |> update_field("expected", :expected, &mask_result_body(&1, scope))
        |> update_field("actual", :actual, &mask_result_body(&1, scope))
        |> update_field("reason", :reason, &body(reason_text(&1), scope))

      true ->
        item
    end
  end

  defp masked_result_key?(kind, item, assertions, scope) do
    id = field(item, "assertion_id", :assertion_id)

    case id && AssertionHelpers.find_assertion_by_id(assertions, id) do
      %{} = assertion ->
        case TestMasking.entry_key(assertion) do
          name when is_binary(name) -> TestMasking.masked_key?(kind, name, scope)
          _ -> true
        end

      _ ->
        true
    end
  end

  defp hide_result_values(item) do
    secrets = compared_values(item)

    item
    |> update_field("expected", :expected, fn _ -> @mask_value end)
    |> update_field("actual", :actual, fn _ -> @mask_value end)
    |> update_field("reason", :reason, &scrub(reason_text(&1), secrets))
  end

  # The values a header or query result may quote in its reason.
  defp compared_values(item) do
    reason = reason_text(field(item, "reason", :reason))

    Enum.filter(
      [field(item, "expected", :expected), field(item, "actual", :actual) | quoted(reason)],
      &(is_binary(&1) and &1 != "")
    )
  end

  # The texts of the header and query assertions that say a name was there
  # or not, or that its value was redacted.
  @valueless_endings [
    " is present",
    " is absent",
    " is not present",
    " not found in response",
    " should not exist but was found",
    ": value redacted"
  ]

  # The values in the texts of the header and query assertions. A result
  # often holds its observed value nowhere else: `actual` is only what
  # `Assertions.Evaluator` can read from a reason, and is cut at a quote. A
  # text of another wording is a value as a whole, since what it quotes is
  # not known.
  defp quoted(reason) when is_binary(reason) do
    values =
      Regex.run(~r/' has value '(.*)' but expected '(.*)'\z/s, reason, capture: :all_but_first) ||
        Regex.run(~r/' value '(.*)' does not (?:contain|match pattern) '(.*)'\z/s, reason,
          capture: :all_but_first
        ) ||
        Regex.run(~r/' expected '(.*)', got '(.*)'\z/s, reason, capture: :all_but_first) ||
        Regex.run(~r/' should not be present but has value: (.*)\z/s, reason,
          capture: :all_but_first
        )

    cond do
      values -> values
      String.ends_with?(reason, @valueless_endings) -> []
      true -> [reason]
    end
  end

  defp quoted(_reason), do: []

  defp scrub(text, secrets) when is_binary(text) do
    # Longest first: one value may contain the other.
    secrets
    |> Enum.sort_by(&byte_size/1, :desc)
    |> Enum.reduce(text, &String.replace(&2, &1, @mask_value))
  end

  defp scrub(other, _secrets), do: other

  defp reason_text(reason), do: AssertionHelpers.reason_text(reason)

  # A decoded JSON body is shown as its encoding, so that is what the
  # patterns are applied to; it stays decoded when they hide nothing.
  defp mask_result_body(value, scope) when is_binary(value), do: body(value, scope)

  defp mask_result_body(value, scope) when is_map(value) or is_list(value) do
    case Jason.encode(value) do
      {:ok, encoded} ->
        masked = body(encoded, scope)
        if masked == encoded, do: value, else: masked

      {:error, _} ->
        value
    end
  end

  defp mask_result_body(value, _scope), do: value

  defp field(item, string_key, atom_key) do
    case Map.fetch(item, string_key) do
      {:ok, value} -> value
      :error -> Map.get(item, atom_key)
    end
  end

  # Only a value that is there: a result without an "actual" stays without.
  defp update_field(item, string_key, atom_key, fun) do
    cond do
      not is_nil(Map.get(item, string_key)) -> Map.update!(item, string_key, fun)
      not is_nil(Map.get(item, atom_key)) -> Map.update!(item, atom_key, fun)
      true -> item
    end
  end

  @doc """
  The stored actual value of the result of assertion `assertion_id` in
  `execution`: `{:ok, value}` or `:error`. An action that accepts an observed
  value reads it here, from the record, and not from what the page was sent.
  """
  @spec stored_actual(map() | nil, term()) :: {:ok, term()} | :error
  def stored_actual(nil, _assertion_id), do: :error

  def stored_actual(execution, assertion_id) do
    execution
    |> Map.get(:assertion_results)
    |> AssertionHelpers.flatten_assertion_results()
    |> Enum.find(&(field(&1, "assertion_id", :assertion_id) == assertion_id))
    |> case do
      nil -> :error
      item -> {:ok, field(item, "actual", :actual)}
    end
  end

  @doc """
  The value assertion `assertion_id` observed in `execution`, as the text an
  accept action takes: the stored one, a decoded body as its JSON encoding.
  `posted` is what the page sent, and only the fallback for a result that
  holds no value (or one that cannot be encoded, which is logged).
  """
  @spec observed_actual(map() | nil, term(), term()) :: term()
  def observed_actual(execution, assertion_id, posted) do
    case stored_actual(execution, assertion_id) do
      {:ok, stored} when is_binary(stored) ->
        stored

      {:ok, stored} when not is_nil(stored) ->
        case Jason.encode(stored) do
          {:ok, encoded} ->
            encoded

          {:error, error} ->
            Logger.warning(
              "[TestDisplayMasking] Observed value of assertion #{inspect(assertion_id)} " <>
                "cannot be encoded, using the posted one: #{inspect(error)}"
            )

            posted
        end

      _ ->
        posted
    end
  end

  @doc """
  Whether an observed value (`observed_actual/3`) was redacted before it was
  stored, whole or in part. Such a value must not be accepted into a test: the
  redaction marker would become its expected value.
  """
  @spec redacted_actual?(term()) :: boolean()
  def redacted_actual?(actual) when is_binary(actual),
    do: String.contains?(actual, [DataRedactor.redacted_value(), ExecutionRedaction.marker()])

  # A JSONPath assertion observes a decoded value.
  def redacted_actual?(%{} = actual) when not is_struct(actual),
    do: actual |> Map.values() |> Enum.any?(&redacted_actual?/1)

  def redacted_actual?(actual) when is_list(actual), do: Enum.any?(actual, &redacted_actual?/1)
  def redacted_actual?(_actual), do: false

  @doc """
  An execution's failure reason masked for display: the body patterns, and
  the values of the masked header and query results it may quote.
  """
  @spec failure_reason(map() | nil, DataMasker.scope()) :: term()
  def failure_reason(nil, _scope), do: nil
  def failure_reason(execution, :unmasked), do: Map.get(execution, :failure_reason)

  def failure_reason(execution, scope) do
    case Map.get(execution, :failure_reason) do
      reason when is_binary(reason) ->
        reason |> scrub(masked_result_values(execution, scope)) |> body(scope)

      other ->
        other
    end
  end

  defp masked_result_values(execution, scope) do
    assertions =
      case Map.get(execution, :test) do
        %{assertions: assertions} -> assertions
        _ -> nil
      end

    execution
    |> Map.get(:assertion_results)
    |> AssertionHelpers.flatten_assertion_results()
    |> Enum.flat_map(fn item ->
      kind = TestMasking.keyed_kind(to_string(field(item, "assertion_type", :assertion_type)))

      if kind && masked_result_key?(kind, item, assertions, scope),
        do: compared_values(item),
        else: []
    end)
  end

  @doc """
  A stored request or response snapshot of an execution masked for display:
  its headers, its body, and its query string, on its own or in its path or
  URL.
  """
  @spec snapshot(term(), DataMasker.scope()) :: term()
  def snapshot(snapshot, :unmasked), do: snapshot

  def snapshot(%{} = snapshot, scope) when not is_struct(snapshot) do
    Map.new(snapshot, fn
      {key, %{} = value} when key in ["headers", :headers] ->
        {key, DataMasker.mask_headers(value, scope)}

      {key, %{} = value} when key in ["query_params", :query_params] ->
        {key, DataMasker.mask_query_params(value, scope)}

      {key, value} when key in ["body", :body, "body_preview", :body_preview] ->
        {key, body(value, scope)}

      {key, value} when key in ["path", :path, "url", :url] and is_binary(value) ->
        {key, DataMasker.mask_url_query(value, scope)}

      {key, value} when key in ["query_string", :query_string] and is_binary(value) ->
        {key, query_string(value, scope)}

      pair ->
        pair
    end)
  end

  def snapshot(other, _scope), do: other

  # `mask_url_query/2` reads a URL, so the query gets the `?` it lacks.
  defp query_string("", _scope), do: ""

  defp query_string(query, scope) do
    "?" <> masked = DataMasker.mask_url_query("?" <> query, scope)
    masked
  end
end
