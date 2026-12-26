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
  alias Alternera.Testing.ExecutionScopeRedaction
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

  The name a header or query result is about is read from its own texts, or
  else from the test's assertion with the same id, which may have been edited
  since. A result whose name cannot be found is masked, since it cannot be
  shown to be harmless. Its expected and actual value are replaced by the
  token and removed from the reason.

  The body patterns are written for whole bodies, so in a body result they
  are applied to whole bodies only. What was taken out of one (a JSONPath's
  value, the text of a `contains`, a path that filters on a value) and a
  reason that may quote it are hidden
  when the tenant has body patterns, unless the result holds the whole body
  and the patterns find nothing in it (`ExecutionScopeRedaction` redacts by
  the same rule).

  A URL result's values lose the query params the tenant masks. A passing
  result keeps what it compared in its `details`, which are masked alike.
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
        mask_body_result(item, type, scope)

      type == "request_url" ->
        item
        |> update_compared(&url(&1, scope))
        |> update_field("reason", :reason, &urls_in_text(reason_text(&1), scope))
        |> update_details(&urls_in_text(&1, scope))

      true ->
        item
    end
  end

  defp masked_result_key?(kind, item, assertions, scope) do
    case result_key(item) || assertion_key(item, assertions) do
      name when is_binary(name) -> TestMasking.masked_key?(kind, name, scope)
      nil -> true
    end
  end

  # The name in what the assertion module wrote.
  defp result_key(item) do
    details = field(item, "details", :details)

    if is_map(details) do
      field(details, "header", :header)
    else
      Enum.find_value([details, reason_text(field(item, "reason", :reason))], fn text ->
        with true <- is_binary(text),
             [name] <-
               Regex.run(~r/\A(?:Header|Query parameter) '([^']+)'/, text,
                 capture: :all_but_first
               ) do
          name
        else
          _ -> nil
        end
      end)
    end
  end

  defp assertion_key(item, assertions) do
    id = field(item, "assertion_id", :assertion_id)

    with true <- not is_nil(id),
         %{} = assertion <- AssertionHelpers.find_assertion_by_id(assertions, id),
         name when is_binary(name) <- TestMasking.entry_key(assertion) do
      name
    else
      _ -> nil
    end
  end

  defp hide_result_values(item) do
    secrets = compared_values(item)

    item
    |> update_compared(fn _ -> @mask_value end)
    |> update_field("reason", :reason, &scrub(reason_text(&1), secrets))
    |> update_field("details", :details, &hide_details/1)
  end

  # What a passing header or query result's `details` say besides the value:
  # a map by allow-list, a text without the values it quotes.
  defp hide_details(%{} = details) when not is_struct(details) do
    Map.new(details, fn {key, value} ->
      if to_string(key) in ["header", "exists", "passed"],
        do: {key, value},
        else: {key, @mask_value}
    end)
  end

  defp hide_details(details) when is_binary(details),
    do: scrub(details, Enum.reject(quoted(details), &(&1 == "")))

  defp hide_details(other), do: other

  # The two values a result compared: its own, and those of the `details` map
  # a passing one holds.
  defp update_compared(item, fun), do: update_compared(item, fun, fun)

  defp update_compared(item, expected_fun, actual_fun) do
    update = fn map ->
      map
      |> update_field("expected", :expected, expected_fun)
      |> update_field("actual", :actual, actual_fun)
    end

    item
    |> update.()
    |> update_field("details", :details, fn
      %{} = details when not is_struct(details) -> update.(details)
      other -> other
    end)
  end

  # `details` that are a text, as a passing header or query result's are.
  defp update_details(item, fun) do
    update_field(item, "details", :details, fn
      text when is_binary(text) -> fun.(text)
      other -> other
    end)
  end

  defp mask_body_result(item, type, scope) do
    whole? = ExecutionScopeRedaction.whole_body?(item)

    if DataMasker.body_patterns(scope) == [] or (whole? and clean_body?(item, scope)) do
      item
    else
      reason = &mask_body_text(&1, type)
      # What `equals` expects is a body too; the others look for a part of one.
      expects_body? = whole? and field(item, "operator", :operator) in [nil, "equals"]

      item
      |> update_compared(
        &if(expects_body? and not fragment?(&1), do: mask_result_body(&1, scope), else: hide(&1)),
        &if(whole?, do: mask_result_body(&1, scope), else: hide(&1))
      )
      |> update_field("reason", :reason, &reason.(reason_text(&1)))
      |> update_details(reason)
      |> update_field("details", :details, fn
        %{} = details when not is_struct(details) ->
          update_field(details, "path", :path, &mask_path/1)

        other ->
          other
      end)
    end
  end

  # Whether no pattern matches in the whole body the result holds.
  defp clean_body?(item, scope) do
    details = field(item, "details", :details)
    actual = field(if(is_map(details), do: details, else: item), "actual", :actual)

    is_binary(actual) and body(actual, scope) == actual
  end

  # How the body assertions word the part of a body they looked for.
  defp fragment?(value) when is_binary(value),
    do: String.starts_with?(value, ["contains '", "does not contain '", "matches '"])

  defp fragment?(_value), do: false

  defp hide(nil), do: nil
  defp hide(_value), do: @mask_value

  @json_path_verdict ~r/\AJSONPath '(.*)' (?:not found in response body|did not match any values|value matches expected)\z/

  # How the texts start that say what is wrong with an assertion or where a
  # body breaks a schema. A schema's errors name a path and a constraint,
  # never a value of the body (`Plugin.Provisional.JsonSchema`).
  @valueless_starts [
    "Schema validation failed: ",
    "Validation failed: ",
    "Schema error: ",
    "Request body validates against JSON Schema",
    "schema is required",
    "schema must be ",
    "path is required",
    "value is required",
    "value must be ",
    "Unknown operator: "
  ]

  defp mask_body_text(text, type) when is_binary(text) do
    if ExecutionScopeRedaction.valueless_body_text?(text) or
         String.starts_with?(text, @valueless_starts) or valueless_verdict?(text),
       do: text,
       else: "#{body_label(type)} compared: value masked"
  end

  defp mask_body_text(other, _type), do: other

  defp valueless_verdict?(text) do
    case Regex.run(@json_path_verdict, text, capture: :all_but_first) do
      [path] -> not compares?(path)
      nil -> false
    end
  end

  # Whether a JSONPath or XPath holds a filter, whose text may be a value of
  # the body: a comparison, or a function given something to look for.
  defp compares?(path) when is_binary(path),
    do: String.contains?(path, ["[?", "=", "<", ">"]) or path =~ ~r/\w\([^)]/

  defp compares?(_path), do: false

  defp mask_path(path), do: if(compares?(path), do: @mask_value, else: path)

  defp body_label("request_body"), do: "Request body"
  defp body_label("response_body"), do: "Response body"

  # A value may be a piece of a query (`token=abc`), which is no URL.
  defp url(value, scope) when is_binary(value) do
    if String.contains?(value, "?"),
      do: DataMasker.mask_url_query(value, scope),
      else: query_string(value, scope)
  end

  defp url(other, _scope), do: other

  # By word, so that a long token is read once.
  defp urls_in_text(text, scope) when is_binary(text) do
    Regex.replace(~r/\S+/, text, fn word ->
      if String.contains?(word, ["?", "="]), do: url(word, scope), else: word
    end)
  end

  defp urls_in_text(other, _scope), do: other

  @doc """
  The `matched_conditions` of an execution masked for display: what each
  condition expected of the request and what the request held, by the rules
  of `assertion_results/2`. A header or parameter condition names a pattern
  when its name holds a `*`, so what it matched may be a masked one, and it
  is hidden.
  """
  @spec matched_conditions(term(), DataMasker.scope()) :: term()
  def matched_conditions(conditions, :unmasked), do: conditions

  def matched_conditions(%{} = conditions, scope) when not is_struct(conditions) do
    Map.new(conditions, fn
      {key, %{} = detail} when not is_struct(detail) ->
        {key, matched_condition(to_string(key), detail, scope)}

      pair ->
        pair
    end)
  end

  def matched_conditions(other, _scope), do: other

  defp matched_condition(kind, detail, scope) when kind in ["url", "path"] do
    actual = field(detail, "actual", :actual)
    masked = url(actual, scope)

    detail
    |> update_field("actual", :actual, fn _ -> masked end)
    |> update_field("pattern", :pattern, fn pattern ->
      shown = url(pattern, scope)

      if quotes_masked?(pattern, shown, actual, masked), do: @mask_value, else: shown
    end)
  end

  defp matched_condition(kind, detail, scope) when kind in ["header", "query"] do
    name = to_string(field(detail, "name", :name))

    if String.contains?(name, "*") or
         TestMasking.masked_key?(TestMasking.keyed_kind(kind), name, scope),
       do: update_compared(detail, fn _ -> @mask_value end),
       else: detail
  end

  # Only `equals` compares a whole body.
  defp matched_condition(kind, detail, scope)
       when kind in ["request_body", "request_body_json", "request_body_xml"] do
    whole? = kind == "request_body" and field(detail, "operator", :operator) == "equals"

    cond do
      DataMasker.body_patterns(scope) == [] -> detail
      whole? -> update_compared(detail, &mask_result_body(&1, scope))
      true -> detail |> update_compared(&hide/1) |> mask_paths()
    end
  end

  # Conditions grouped under a combinator.
  defp matched_condition(_kind, detail, scope), do: matched_conditions(detail, scope)

  defp mask_paths(detail) do
    detail
    |> update_field("json_path", :json_path, &mask_path/1)
    |> update_field("xpath", :xpath, &mask_path/1)
  end

  # Whether a URL pattern quotes what was masked in the URL it matched. One
  # found in the URL as it is does when its shown form is not in the masked
  # URL. Of one with wildcards or a regex, each literal piece is looked for.
  defp quotes_masked?(pattern, shown, actual, masked)
       when is_binary(pattern) and pattern != "" and is_binary(actual) and is_binary(shown) do
    if String.contains?(actual, pattern) do
      not String.contains?(masked, shown)
    else
      actual = String.downcase(actual)
      masked = String.downcase(masked)

      pattern
      |> String.downcase()
      |> String.split(~r/[*^$()\[\]{}|+?.\\]/, trim: true)
      |> Enum.any?(&(String.contains?(actual, &1) and not String.contains?(masked, &1)))
    end
  end

  defp quotes_masked?(_pattern, _shown, _actual, _masked), do: false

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
        Regex.run(~r/' (?:equals|contains|matches pattern) '(.*)'\z/s, reason,
          capture: :all_but_first
        ) ||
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
  the values of the masked results it may quote.
  """
  @spec failure_reason(map() | nil, DataMasker.scope()) :: term()
  def failure_reason(nil, _scope), do: nil
  def failure_reason(execution, :unmasked), do: Map.get(execution, :failure_reason)

  def failure_reason(execution, scope) do
    case Map.get(execution, :failure_reason) do
      reason when is_binary(reason) ->
        reason
        |> mask_quoted_reasons(execution, scope)
        |> scrub(masked_result_values(execution, scope))
        |> body(scope)
        |> urls_in_text(scope)

      other ->
        other
    end
  end

  # The failure reason quotes the reasons of the failed results.
  defp mask_quoted_reasons(text, execution, scope) do
    shown = execution |> assertion_results(scope) |> reasons()

    execution
    |> Map.get(:assertion_results)
    |> reasons()
    |> Enum.zip(shown)
    |> Enum.filter(fn {stored, shown} ->
      is_binary(stored) and stored != "" and is_binary(shown)
    end)
    # Longest first: one reason may contain the other.
    |> Enum.sort_by(fn {stored, _shown} -> byte_size(stored) end, :desc)
    |> Enum.reduce(text, fn {stored, shown}, text -> String.replace(text, stored, shown) end)
  end

  defp reasons(results) do
    results
    |> AssertionHelpers.flatten_assertion_results()
    |> Enum.map(&reason_text(field(&1, "reason", :reason)))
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
