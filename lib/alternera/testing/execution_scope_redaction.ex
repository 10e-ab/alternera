defmodule Alternera.Testing.ExecutionScopeRedaction do
  @moduledoc """
  Keeps what an exchange's redaction removes out of its test execution.

  A `test_executions` row is a second record of the request a mock or a spy
  matched: a snapshot with the query string and the start of the body, the
  values the conditions matched and the values the assertions compared.
  `TestExecutionRecorder` passes every row and every live broadcast through
  `execution/2` with the exchange's `Alternera.DataRedactor.Scope`, so the
  execution holds no value the exchange row lost. Verdicts are never
  changed: they were reached on the real values before this runs.

  An assertion module writes the values it compared into its texts, and a
  text cannot be redacted by name. So for a header or query parameter on
  the lists, a text is kept only when it is one of the fixed ones that say
  the name was there or not (`@presence_texts`), and is replaced otherwise.

  The body patterns are written for whole bodies: `"token":"[^"]+"` does not
  match the bare value a JSONPath assertion extracted. An assertion on a body
  therefore keeps its values only when the whole body is at hand and the
  patterns find nothing in it. Otherwise a whole body is redacted by the
  patterns and everything else taken from it is replaced.

  A mock's `response_snapshot` is the response stored on the test, not
  something received, and stays (as in `ExecutionRedaction`).
  """

  alias Alternera.DataRedactor
  alias Alternera.DataRedactor.Scope
  alias Alternera.Testing.TestMasking

  @marker DataRedactor.redacted_value()

  # What a result says of itself and its verdict; the rest may hold a value.
  @result_keys ~w(type assertion_type assertion_id description enabled skipped operator
                  passed evaluation_duration_us)

  # What a group says of itself. A node with no `assertion_type` that holds
  # more is an evaluation that crashed, whose message can quote a value.
  @group_keys ~w(type combinator not enabled passed skipped total passed_count failed_count
                 evaluation_duration_us assertion_id description)

  # The keys of a passing result's `details` that hold no compared value.
  @detail_keys ~w(header passed exists path normalized ignored_fields validated schema_type)

  @presence_texts [
    " is present",
    " is absent",
    " is not present",
    " not found in response",
    " should not exist but was found"
  ]

  @body_texts [
    "Request body not available or empty",
    "Request body matches expected value",
    "Request body matches expected JSON (normalized)",
    "Request body does not match expected value",
    "Request body JSON does not match expected JSON",
    "Request body is not valid JSON",
    "Request body is empty as expected",
    "Request body is present as expected",
    "Expected a request body, got none",
    "Response body not available",
    "Response body does not match expected value",
    "Response body JSON does not match expected JSON",
    "Response body is not valid JSON"
  ]

  # The operators whose failure reports the whole body as `actual`.
  @whole_body_operators ~w(equals contains not_contains matches matches_regex)

  # How the body assertions word the part of a body they looked for.
  @fragment_prefixes ["contains '", "does not contain '", "matches '"]

  @body_conditions ~w(request_body request_body_json request_body_xml)

  @doc """
  An execution's attributes with every value `scope` redacts removed.
  Unchanged when the scope redacts nothing.
  """
  @spec execution(map(), Scope.t()) :: map()
  def execution(attrs, %Scope{} = scope) when is_map(attrs) do
    if Scope.empty?(scope) do
      attrs
    else
      request_clean? = request_clean?(Map.get(attrs, :request_snapshot), scope)

      attrs
      |> update_map(:request_snapshot, &snapshot(&1, scope, :request))
      |> update_map(:matched_conditions, &conditions(&1, scope, request_clean?))
      |> redact_response_snapshot(scope)
      |> redact_results(scope, request_clean?)
    end
  end

  @doc """
  A probe's assertion results and the response headers and body its
  execution keeps, with every value `scope` redacts removed. `body` is the
  whole response body: cut it afterwards, since a pattern does not match a
  secret the cut split.
  """
  @spec probe_response(term(), map(), term(), Scope.t()) :: {term(), map(), term()}
  def probe_response(results, headers, body, %Scope{} = scope) do
    if Scope.empty?(scope) do
      {results, headers, body}
    else
      redacted = DataRedactor.redact_body(body, scope, :response)

      # A probe's assertions are evaluated without a request.
      clean = %{
        request: not Scope.active?(scope, :request),
        response: not Scope.active?(scope, :response) or (is_binary(body) and redacted == body)
      }

      {result(results, scope, clean), DataRedactor.redact_headers(headers, scope), redacted}
    end
  end

  @doc "Whether `text` is one a body assertion writes that holds no part of the body."
  @spec valueless_body_text?(String.t()) :: boolean()
  def valueless_body_text?(text), do: text in @body_texts

  defp update_map(attrs, key, fun) do
    case attrs do
      %{^key => %{} = value} -> Map.put(attrs, key, fun.(value))
      _ -> attrs
    end
  end

  defp redact_response_snapshot(%{execution_type: type} = attrs, _scope)
       when type in [:mock, "mock"],
       do: attrs

  defp redact_response_snapshot(attrs, scope),
    do: update_map(attrs, :response_snapshot, &snapshot(&1, scope, :response))

  # ---- Snapshots ---------------------------------------------------------

  defp snapshot(snapshot, scope, side) do
    cut? = field(snapshot, :body_truncated) == true

    Map.new(snapshot, fn {key, value} ->
      case to_string(key) do
        "query_string" -> {key, query_string(value, scope)}
        name when name in ["path", "url"] -> {key, DataRedactor.redact_url_query(value, scope)}
        "headers" -> {key, DataRedactor.redact_headers(value, scope)}
        "body" -> {key, snapshot_body(value, scope, side, cut?)}
        _ -> {key, value}
      end
    end)
  end

  # `redact_url_query/2` reads a URL, so the query gets the `?` it lacks.
  defp query_string(query, scope) when is_binary(query) and query != "" do
    "?" <> redacted = DataRedactor.redact_url_query("?" <> query, scope)
    redacted
  end

  defp query_string(query, _scope), do: query

  # The snapshot was cut before it came here, and a pattern does not match
  # the start of a secret the cut split.
  defp snapshot_body(body, scope, side, true) when is_binary(body),
    do: if(Scope.active?(scope, side), do: @marker, else: body)

  defp snapshot_body(body, scope, side, _cut?), do: DataRedactor.redact_body(body, scope, side)

  # ---- Whether a body holds anything the patterns redact -----------------

  defp request_clean?(snapshot, scope) do
    not Scope.active?(scope, :request) or
      (is_map(snapshot) and field(snapshot, :body_truncated) != true and
         field(snapshot, :body_redacted) != true and
         clean_body?(field(snapshot, :body), scope, :request))
  end

  # The bare placeholder stands in for a body the patterns never saw.
  defp clean_body?("[Binary data: " <> _rest, _scope, _side), do: false

  defp clean_body?(body, scope, side) when is_binary(body),
    do: DataRedactor.redact_body(body, scope, side) == body

  defp clean_body?(_body, _scope, _side), do: false

  # A spy's row has no copy of the response: a body assertion that reports
  # the whole body is where it is found.
  defp response_clean?(results, scope) do
    not Scope.active?(scope, :response) or
      results
      |> leaves()
      |> Enum.find_value(&whole_response_body/1)
      |> clean_body?(scope, :response)
  end

  defp whole_response_body(leaf) do
    if assertion_type(leaf) == "response_body" and whole_body?(leaf) do
      body = compared_actual(leaf)
      if is_binary(body), do: body
    end
  end

  defp compared_actual(leaf) do
    case field(leaf, :details) do
      %{} = details -> field(details, :actual)
      _ -> field(leaf, :actual)
    end
  end

  @doc """
  Whether body assertion result `leaf` holds the whole body as its `actual`:
  a JSONPath's value and the start that `is_empty` quotes are parts of one.
  """
  @spec whole_body?(map()) :: boolean()
  def whole_body?(leaf) do
    case field(leaf, :details) do
      %{} = details -> is_nil(field(details, :path))
      _ -> field(leaf, :operator) in @whole_body_operators
    end
  end

  # ---- Assertion results -------------------------------------------------

  defp redact_results(%{assertion_results: results} = attrs, scope, request_clean?) do
    clean = %{request: request_clean?, response: response_clean?(results, scope)}
    Map.put(attrs, :assertion_results, result(results, scope, clean))
  end

  defp redact_results(attrs, _scope, _request_clean?), do: attrs

  defp leaves(nodes) when is_list(nodes), do: Enum.flat_map(nodes, &leaves/1)

  defp leaves(%{} = node) do
    if assertion_type(node),
      do: [node],
      else: leaves(field(node, :assertions)) ++ leaves(field(node, :groups))
  end

  defp leaves(_other), do: []

  defp result(nodes, scope, clean) when is_list(nodes),
    do: Enum.map(nodes, &result(&1, scope, clean))

  defp result(%{} = node, scope, clean) do
    case assertion_type(node) do
      nil ->
        Map.new(node, fn {key, value} ->
          case to_string(key) do
            name when name in ["assertions", "groups"] -> {key, result(value, scope, clean)}
            name when name in @group_keys -> {key, value}
            _ -> {key, withheld(value)}
          end
        end)

      type ->
        leaf(type, node, scope, clean)
    end
  end

  defp result(other, _scope, _clean), do: other

  defp leaf("request_body", node, scope, clean),
    do: body_leaf(node, scope, :request, clean.request)

  defp leaf("response_body", node, scope, clean),
    do: body_leaf(node, scope, :response, clean.response)

  defp leaf("request_url", node, %Scope{query_params: []}, _clean), do: node

  defp leaf("request_url", node, scope, _clean) do
    withhold(node, fn
      name, value when is_binary(value) ->
        # A reason quotes two URLs in prose, where a query has no clear end.
        if name in ["reason", "message"] and String.contains?(value, "?"),
          do: "Request URL compared: value redacted",
          else: DataRedactor.redact_url_query(value, scope)

      _name, value ->
        withheld(value)
    end)
  end

  defp leaf(type, node, scope, _clean) do
    case TestMasking.keyed_kind(type) do
      nil -> node
      kind -> keyed_leaf(node, kind, hidden_names(kind, scope))
    end
  end

  # The name is read from what the assertion module wrote, since a result
  # does not carry it: its texts start with the name, a passing response
  # header's details hold it.
  defp keyed_leaf(node, _kind, []), do: node

  # A comparing assertion whose text never names the header or parameter
  # (the response had none at all, a bad regex): unplaceable, and its
  # `expected` is compared elsewhere too, so it is kept from this leaf.
  @no_name_texts ["Response headers not available", "Request headers not available"]
  @no_name_prefixes ["Invalid regex pattern"]

  defp keyed_leaf(node, kind, names) do
    prefixes = Enum.map(names, &(label(kind) <> " '" <> &1 <> "'"))
    subjects = subjects(node)

    cond do
      unplaceable?(node, subjects) ->
        withhold(node, fn _name, value -> withheld(value) end)

      Enum.any?(subjects, &hidden_prefix(&1, prefixes)) ->
        withhold(node, fn
          name, text when name in ["reason", "message", "details"] and is_binary(text) ->
            keyed_text(text, prefixes)

          _name, value ->
            withheld(value)
        end)

      # A value nobody can place is not shown to be harmless.
      subjects == [] and not is_nil(field(node, :actual)) ->
        withhold(node, fn _name, value -> withheld(value) end)

      true ->
        node
    end
  end

  defp unplaceable?(node, subjects) do
    comparing? =
      to_string(field(node, :operator)) in ["equals", "contains", "matches", "matches_regex"]

    comparing? and
      Enum.any?(subjects, fn text ->
        text in @no_name_texts or String.starts_with?(text, @no_name_prefixes)
      end)
  end

  defp subjects(node) do
    details = field(node, :details)
    header = if is_map(details), do: field(details, :header)

    Enum.filter(
      [
        field(node, :reason),
        field(node, :message),
        details,
        header && label(:header) <> " '#{header}'"
      ],
      &is_binary/1
    )
  end

  defp keyed_text(text, prefixes) do
    case hidden_prefix(text, prefixes) do
      nil ->
        @marker

      size ->
        <<subject::binary-size(^size), rest::binary>> = text
        if rest in @presence_texts, do: text, else: subject <> ": value redacted"
    end
  end

  # The length of the hidden name's prefix in `text`, nil when it is about
  # another name.
  defp hidden_prefix(text, prefixes) do
    Enum.find_value(prefixes, fn prefix ->
      size = byte_size(prefix)

      if byte_size(text) >= size and
           String.downcase(binary_part(text, 0, size)) == String.downcase(prefix),
         do: size
    end)
  end

  defp label(:header), do: "Header"
  defp label(:query), do: "Query parameter"

  # A `Referer` is a URL and loses the query parameters its request lost.
  defp hidden_names(:header, %Scope{query_params: []} = scope), do: scope.headers
  defp hidden_names(:header, scope), do: ["referer" | scope.headers]
  defp hidden_names(:query, scope), do: scope.query_params

  defp body_leaf(node, _scope, _side, true), do: node

  defp body_leaf(node, scope, side, false) do
    whole? = whole_body?(node)
    operator = field(node, :operator)

    withhold(node, fn
      name, text when name in ["reason", "message", "details"] and is_binary(text) ->
        if text in @body_texts, do: text, else: "#{side_label(side)} compared: value redacted"

      "actual", value when whole? ->
        whole_body(value, scope, side)

      # What `equals` expects is a body too; the others look for a part of one.
      "expected", value when whole? and operator in [nil, "equals"] ->
        whole_body(value, scope, side)

      _name, value ->
        withheld(value)
    end)
  end

  defp side_label(:request), do: "Request body"
  defp side_label(:response), do: "Response body"

  defp whole_body(value, scope, side) when is_binary(value) do
    if String.starts_with?(value, @fragment_prefixes),
      do: @marker,
      else: DataRedactor.redact_body(value, scope, side)
  end

  defp whole_body(value, _scope, _side), do: withheld(value)

  # By allow-list, so a field a future assertion adds is withheld until it
  # is listed. `fun` gets each other field's name and value.
  defp withhold(node, fun) do
    Map.new(node, fn {key, value} ->
      name = to_string(key)

      cond do
        name in @result_keys -> {key, value}
        name == "details" and is_map(value) -> {key, details(value, fun)}
        true -> {key, fun.(name, value)}
      end
    end)
  end

  defp details(details, fun) do
    Map.new(details, fn {key, value} ->
      name = to_string(key)
      if name in @detail_keys, do: {key, value}, else: {key, fun.(name, value)}
    end)
  end

  # ---- Matched conditions ------------------------------------------------

  # `Alternera.Matching` names each detail by its condition's kind.
  defp conditions(conditions, scope, request_clean?) do
    Map.new(conditions, fn
      {key, %{} = detail} -> {key, condition(to_string(key), detail, scope, request_clean?)}
      pair -> pair
    end)
  end

  defp condition(kind, detail, scope, _request_clean?) when kind in ["url", "path"] do
    Map.new(detail, fn {key, value} -> {key, DataRedactor.redact_url_query(value, scope)} end)
  end

  defp condition(kind, detail, scope, _request_clean?) when kind in ["header", "query"] do
    kind = TestMasking.keyed_kind(kind)
    name = String.downcase(to_string(field(detail, :name)))

    if Enum.any?(hidden_names(kind, scope), &names?(name, String.downcase(&1))),
      do: hide_compared(detail),
      else: detail
  end

  defp condition(kind, detail, _scope, false) when kind in @body_conditions,
    do: hide_compared(detail)

  defp condition(_kind, detail, scope, request_clean?),
    do: conditions(detail, scope, request_clean?)

  # A `*` makes a condition's name a prefix (`Matching.Conditions`), so what
  # it matched may be any name the prefix covers.
  defp names?(condition_name, hidden) do
    if String.contains?(condition_name, "*"),
      do: String.starts_with?(hidden, String.replace(condition_name, "*", "")),
      else: condition_name == hidden
  end

  defp hide_compared(detail) do
    Map.new(detail, fn {key, value} ->
      if to_string(key) in ["expected", "actual"], do: {key, withheld(value)}, else: {key, value}
    end)
  end

  # ---- Shared ------------------------------------------------------------

  defp assertion_type(node) do
    case field(node, :assertion_type) do
      nil -> nil
      type -> to_string(type)
    end
  end

  # Results are atom-keyed from the evaluator, string-keyed from a mock.
  defp field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  # nil says a value was absent, which is not a value.
  defp withheld(nil), do: nil
  defp withheld(_value), do: @marker
end
