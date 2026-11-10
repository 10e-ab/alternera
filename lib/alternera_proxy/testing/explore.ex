defmodule AlterneraProxy.Testing.Explore do
  @moduledoc """
  A tenant's mocks and spies read as a whole, the way `grep` and "find
  references" read a repository (`Mcp.TestExploreTools`: `grep_tests`,
  `find_test_references`; `Mcp.TestRefactorTools` builds its change sets on
  the same texts).

  A test's text is the one the test editor's Text layout shows
  (`TestText.render/1`), built from the test masked for the caller
  (`TestMasking.mask/2` with `MaskingAccess.scope/2`), so a search shows no
  value `get_test` would not: a header, query or body value the tenant masks
  reads as the mask token, and matching a pattern against it finds the
  token, not the value.

  Probes are left out while the Probes feature is off
  (`Features.probes_enabled?/0`), as `list_tests` leaves them out.

  ## Search

  `search/3` runs a regex per line of every text. Each line is matched under
  `RegexCache`'s match limit (a pattern that backtracks without end fails
  that line, counted in `skipped_lines`), on its first #{2_000} bytes, and
  the search as a whole stops after #{5_000} ms, answering `timed_out: true`
  with the hits it found. Each hit names its test and where the line is:
  the top-level field and, inside a list (`conditions`,
  `response_headers`), the item's index (`conditions[1]`).

  ## References

  `references/4` finds the tests that name a host, a path, a header, a
  query parameter, a `{{VARIABLE}}`, an environment or a label, reading the
  stored fields themselves rather than the text (`kinds/0`).
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Matching.Conditions
  alias AlterneraProxy.RegexCache
  alias AlterneraProxy.Testing.ConditionEvaluator
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestDocument
  alias AlterneraProxy.Testing.TestMasking
  alias AlterneraProxy.Testing.TestText
  alias AlterneraProxy.VariablePlaceholders

  @line_cap 2_000
  @text_cap 300
  @time_budget_ms 5_000

  @kinds ~w(host path header query variable environment label)

  # The fields a text writes as a list of items, each placed by its index.
  @list_fields ~w(conditions response_headers)

  @doc "What `references/4` finds."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  # ── reading ───────────────────────────────────────────────────────────

  @doc """
  The tenant's tests as `actor` may read them, in the matcher's order
  (priority, then the oldest first), probes left out while they are off.
  """
  @spec read_tests(String.t(), term()) :: {:ok, [struct()]} | {:error, String.t()}
  def read_tests(tenant_id, actor) do
    Test
    |> Ash.Query.sort(priority: :asc, inserted_at: :asc)
    |> without_probes()
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, tests} ->
        {:ok, tests}

      {:error, error} ->
        Logger.error("Testing.Explore: reading the tests failed: #{inspect(error)}")

        {:error,
         "Could not read the tests: #{Exception.message(Ash.Error.to_error_class(error))}"}
    end
  end

  defp without_probes(query) do
    if AlterneraProxy.Features.probes_enabled?(),
      do: query,
      else: Ash.Query.filter(query, type != :probe)
  end

  @doc "The masking scope of `actor` in `tenant_id` (`MaskingAccess.scope/2`)."
  @spec scope(term(), String.t()) :: term()
  def scope(actor, tenant_id), do: MaskingAccess.scope(actor, tenant_id)

  @doc """
  The document of `test` as `scope` shows it: masked, as the editor's Text
  layout and `get_test` show it.
  """
  @spec display(struct() | map(), term()) :: TestDocument.t()
  def display(test, scope), do: test |> TestMasking.mask(scope) |> TestDocument.from_stored()

  @doc """
  A document (the real one, not masked) as `scope` would see it saved: its
  stored form masked. For a change's after-text.
  """
  @spec display_doc(TestDocument.t(), term()) :: TestDocument.t()
  def display_doc(doc, scope) do
    doc
    |> TestDocument.to_stored()
    |> TestMasking.mask(scope)
    |> TestDocument.from_stored()
  end

  @doc "`test`'s text as `scope` shows it (`TestText.render/1`)."
  @spec text(struct(), term()) :: String.t()
  def text(test, scope), do: test |> display(scope) |> TestText.render()

  @doc """
  The test `ref` names among `tests`: its id, else its name (ignoring case)
  when only one test has it.
  """
  @spec find_test([struct()], String.t()) :: {:ok, struct()} | {:error, String.t()}
  def find_test(tests, ref) when is_binary(ref) do
    ref = String.trim(ref)

    case Enum.find(tests, &(to_string(&1.id) == ref)) do
      nil ->
        case Enum.filter(tests, &(String.downcase(&1.name || "") == String.downcase(ref))) do
          [test] ->
            {:ok, test}

          [] ->
            {:error, "No test #{inspect(ref)}: give its id or its name"}

          several ->
            {:error,
             "#{length(several)} tests are named #{inspect(ref)}: give the id (" <>
               Enum.map_join(several, ", ", &to_string(&1.id)) <> ")"}
        end

      test ->
        {:ok, test}
    end
  end

  def find_test(_tests, _ref), do: {:error, "Give the test's id or name"}

  @doc "A short label for a test in messages: its name, else its id."
  @spec label(map()) :: String.t()
  def label(%{name: name}) when is_binary(name) and name != "", do: name
  def label(%{id: id}), do: to_string(id)

  # ── search ────────────────────────────────────────────────────────────

  @doc """
  `pattern` compiled: as a regex, or as the text itself with `literal:
  true`; ignoring case unless `case_sensitive: true`.
  """
  @spec compile(String.t(), keyword()) :: {:ok, Regex.t()} | {:error, String.t()}
  def compile(pattern, opts \\ [])

  def compile(pattern, opts) when is_binary(pattern) and pattern != "" do
    source = if Keyword.get(opts, :literal), do: Regex.escape(pattern), else: pattern
    flags = if Keyword.get(opts, :case_sensitive), do: "u", else: "iu"

    case Regex.compile(source, flags) do
      {:ok, regex} -> {:ok, regex}
      {:error, {reason, at}} -> {:error, "The pattern does not compile at #{at}: #{reason}"}
    end
  end

  def compile(_pattern, _opts), do: {:error, "Give a pattern"}

  @doc """
  The hits of `regex` in `documents` (`%{test, test_id, type, text}`).
  Options: `:context`, lines shown before and after each hit (0 to 5);
  `:limit`, the hits returned (default 100). Returns the hits in order, the
  total count, a count per test with the fields its hits are in, and
  `skipped_lines` and `timed_out`.
  """
  @spec search([map()], Regex.t(), keyword()) :: map()
  def search(documents, regex, opts \\ []) do
    context = opts |> Keyword.get(:context, 0) |> max(0) |> min(5)
    limit = Keyword.get(opts, :limit, 100)
    deadline = now() + Keyword.get(opts, :time_budget_ms, @time_budget_ms)

    {late, found} =
      documents
      |> Enum.flat_map(&document_hits(&1, regex, context, deadline))
      |> Enum.split_with(&Map.get(&1, :late))

    {skipped, hits} = Enum.split_with(found, &Map.get(&1, :skipped))

    %{
      matches: Enum.take(hits, limit),
      count: length(hits),
      truncated: length(hits) > limit,
      tests: per_test(hits),
      skipped_lines: length(skipped),
      timed_out: late != []
    }
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp document_hits(document, regex, context, deadline) do
    lines = String.split(document.text, "\n")
    indexed = lines |> Enum.with_index() |> Enum.zip(places(lines))

    for {{line, index}, place} <- indexed, hit = match(regex, line, deadline), hit != false do
      %{
        test: document.test,
        test_id: document.test_id,
        type: document.type,
        line: index + 1,
        field: place,
        text: cut(line)
      }
      |> with_context(lines, index, context)
      |> mark(hit)
    end
  end

  defp match(regex, line, deadline) do
    if now() > deadline do
      :late
    else
      case RegexCache.run_compiled(regex, head(line)) do
        {:ok, matched?} -> matched?
        {:error, _reason} -> :skipped
      end
    end
  end

  # The first `@line_cap` bytes of a line, cut back to a whole character:
  # the regex is compiled for UTF-8, and `:re.run` raises on a subject cut
  # inside a character.
  defp head(line) when byte_size(line) <= @line_cap, do: line

  defp head(line) do
    case :unicode.characters_to_binary(binary_part(line, 0, @line_cap)) do
      {:incomplete, whole, _rest} -> whole
      {:error, whole, _rest} -> whole
      whole -> whole
    end
  end

  defp mark(hit, :skipped), do: Map.put(hit, :skipped, true)
  defp mark(hit, :late), do: Map.put(hit, :late, true)
  defp mark(hit, true), do: hit

  defp with_context(hit, _lines, _index, 0), do: hit

  defp with_context(hit, lines, index, context) do
    from = max(index - context, 0)

    Map.merge(hit, %{
      before: lines |> Enum.slice(from, index - from) |> Enum.map(&cut/1),
      after: lines |> Enum.slice(index + 1, context) |> Enum.map(&cut/1)
    })
  end

  defp per_test(hits) do
    hits
    |> Enum.group_by(&{&1.test, &1.test_id})
    |> Enum.map(fn {{name, id}, hits} ->
      %{
        test: name,
        test_id: id,
        matches: length(hits),
        in: hits |> Enum.map(& &1.field) |> Enum.reject(&is_nil/1) |> Enum.uniq()
      }
    end)
    |> Enum.sort_by(&{&1.test, &1.test_id})
  end

  defp cut(line) when byte_size(line) <= @text_cap, do: line
  defp cut(line), do: String.slice(line, 0, @text_cap) <> "…"

  @doc """
  For each line of a test's text, where it is: the top-level field, and
  inside a list the item's index (`conditions[1]`); nil before the first
  field.
  """
  @spec places([String.t()]) :: [String.t() | nil]
  def places(lines) do
    {places, _state} =
      Enum.map_reduce(lines, {nil, nil, -1}, fn line, {field, item_indent, index} ->
        indent = byte_size(line) - byte_size(String.trim_leading(line, " "))
        trimmed = String.trim_leading(line)
        key = if indent == 0, do: top_level_key(line)

        cond do
          trimmed == "" ->
            {place(field, index), {field, item_indent, index}}

          key != nil ->
            {key, {key, nil, -1}}

          field in @list_fields and (String.starts_with?(trimmed, "- ") or trimmed == "-") ->
            item_indent = item_indent || indent

            if indent == item_indent,
              do: {place(field, index + 1), {field, item_indent, index + 1}},
              else: {place(field, index), {field, item_indent, index}}

          true ->
            {place(field, index), {field, item_indent, index}}
        end
      end)

    places
  end

  defp place(field, -1), do: field
  defp place(field, index), do: "#{field}[#{index}]"

  defp top_level_key(line) do
    case :binary.match(line, ":") do
      {at, 1} ->
        key = binary_part(line, 0, at)
        if key =~ ~r/^[a-z_][a-z0-9_]*$/, do: key

      :nomatch ->
        nil
    end
  end

  @doc "The search documents of `tests` as `scope` shows them."
  @spec documents([struct()], term()) :: [map()]
  def documents(tests, scope) do
    Enum.map(tests, fn test ->
      %{
        test: label(test),
        test_id: to_string(test.id),
        type: to_string(test.type),
        text: text(test, scope)
      }
    end)
  end

  # ── references ───────────────────────────────────────────────────────

  @doc """
  The places in `tests` that name `name` of `kind` (`kinds/0`); without a
  name, every name of the kind with the tests that use it. Options:
  `:limit` (default 200). Names are compared ignoring case, but for a path
  and a variable.

    * `host`: the tests whose `host_pattern` takes the host (a test without
      one takes every host and is counted apart, in `any_host`), and the
      `host` and `url` condition rows that name it;
    * `path`: the tests whose `path` or `url` condition rows match the path
      (`ConditionEvaluator`, as the matcher evaluates them);
    * `header` and `query`: condition rows, response headers, the request a
      test was made from and assertions that name it;
    * `variable`: the `{{NAME}}` references in conditions, assertions and
      the host pattern;
    * `environment`: the tests that load an environment's variables (its id);
    * `label`: the tests with a label of that key.
  """
  @spec references([struct()], String.t(), String.t() | nil, keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def references(tests, kind, name, opts \\ [])

  def references(tests, kind, name, opts) when kind in @kinds do
    limit = Keyword.get(opts, :limit, 200)

    case blank(name) do
      nil -> {:ok, names(tests, kind, limit)}
      name -> {:ok, places_of(tests, kind, name, limit)}
    end
  end

  def references(_tests, kind, _name, _opts),
    do: {:error, "kind must be one of #{Enum.join(@kinds, ", ")}, not #{inspect(kind)}"}

  defp blank(nil), do: nil

  defp blank(name) when is_binary(name) do
    case String.trim(name) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp places_of(tests, "host", host, limit) do
    {any, pinned} = Enum.split_with(tests, &is_nil(&1.host_pattern))
    host = String.downcase(host)

    places =
      for test <- pinned,
          place <- host_places(test, host),
          do: Map.merge(row(test), place)

    places =
      places ++ for(test <- any, place <- host_rows(test, host), do: Map.merge(row(test), place))

    %{kind: "host", name: host, places: Enum.take(places, limit), count: length(places)}
    |> Map.put(:truncated, length(places) > limit)
    |> Map.put(:any_host, %{
      count: length(any),
      note: "Tests without a host_pattern take every host; their conditions decide"
    })
  end

  defp places_of(tests, kind, name, limit) do
    places =
      for test <- tests, place <- named(test, kind, name), do: Map.merge(row(test), place)

    %{
      kind: kind,
      name: name,
      places: Enum.take(places, limit),
      count: length(places),
      truncated: length(places) > limit
    }
  end

  defp row(test),
    do: %{
      test: label(test),
      test_id: to_string(test.id),
      type: to_string(test.type),
      enabled: test.enabled,
      priority: test.priority
    }

  defp host_places(test, host) do
    pattern_hit =
      if host_matches?(test.host_pattern, host),
        do: [%{in: "host_pattern", pattern: test.host_pattern}],
        else: []

    pattern_hit ++ host_rows(test, host)
  end

  defp host_matches?(pattern, host) do
    HostPattern.match?(pattern, host, nil)
  rescue
    error ->
      Logger.warning(
        "Testing.Explore: host pattern #{inspect(pattern)} failed: #{inspect(error)}"
      )

      false
  end

  defp host_rows(test, host) do
    for {row, index} <- condition_rows(test),
        row["type"] in ["host", "url"],
        pattern = Conditions.host_pattern(row),
        String.contains?(String.downcase(pattern), host),
        do: %{in: "conditions[#{index}]", condition: row["type"]}
  end

  defp named(test, "path", path) do
    request = %{
      method: "GET",
      path: path,
      url: "http://host" <> path,
      host: "host",
      headers: %{},
      query_params: %{},
      query_string: nil,
      body: ""
    }

    for {row, index} <- condition_rows(test),
        row["type"] in ["path", "url"],
        path_row_matches?(row, request),
        do: %{in: "conditions[#{index}]", condition: row["type"], operator: row["operator"]}
  end

  defp named(test, "header", name) do
    name = String.downcase(name)

    rows =
      for {row, index} <- condition_rows(test),
          TestMasking.keyed_kind(row["type"]) == :header,
          String.downcase(field_of(row, :header) || "") == name,
          do: %{in: "conditions[#{index}]"}

    rows ++
      keyed("response_headers", test.response_headers, name) ++
      keyed("request_headers", test.request_headers, name) ++
      assertion_places(test.assertions, :header, name)
  end

  defp named(test, "query", name) do
    name = String.downcase(name)

    rows =
      for {row, index} <- condition_rows(test),
          TestMasking.keyed_kind(row["type"]) == :query,
          String.downcase(field_of(row, :query) || "") == name,
          do: %{in: "conditions[#{index}]"}

    rows ++
      keyed("query_params", test.query_params, name) ++
      assertion_places(test.assertions, :query, name)
  end

  defp named(test, "variable", name) do
    for {field, value} <- [
          host_pattern: test.host_pattern,
          conditions: test.conditions,
          assertions: test.assertions
        ],
        name in variables_in(value),
        do: %{in: to_string(field)}
  end

  defp named(test, "environment", id) do
    if to_string(test.environment_id) == id, do: [%{in: "environment_id"}], else: []
  end

  defp named(test, "label", key) do
    key = String.downcase(key)

    for {label, value} <- test.labels || %{},
        String.downcase(to_string(label)) == key,
        do: %{in: "labels", value: value}
  end

  defp path_row_matches?(row, request) do
    match?({:match, _}, ConditionEvaluator.evaluate_condition(row, request))
  rescue
    error ->
      Logger.warning("Testing.Explore: a path row could not be evaluated: #{inspect(error)}")
      false
  end

  defp keyed(field, map, name) when is_map(map) do
    if Enum.any?(map, fn {key, _value} -> String.downcase(to_string(key)) == name end),
      do: [%{in: field}],
      else: []
  end

  defp keyed(_field, _map, _name), do: []

  defp assertion_places(assertions, kind, name) do
    found =
      assertions
      |> entries()
      |> Enum.any?(fn entry ->
        TestMasking.keyed_kind(entry["type"]) == kind and
          String.downcase(to_string(TestMasking.entry_key(entry) || "")) == name
      end)

    if found, do: [%{in: "assertions"}], else: []
  end

  # Every map with a "type" in a JSON tree.
  @doc false
  @spec entries(term()) :: [map()]
  def entries(%{"type" => type} = entry) when is_binary(type) do
    [entry | entry |> Map.values() |> Enum.flat_map(&entries/1)]
  end

  def entries(map) when is_map(map), do: map |> Map.values() |> Enum.flat_map(&entries/1)
  def entries(list) when is_list(list), do: Enum.flat_map(list, &entries/1)
  def entries(_other), do: []

  @doc "The header or query name a condition row names (`Conditions.field_name/2`)."
  @spec field_of(map(), :header | :query) :: String.t() | nil
  def field_of(row, kind) do
    Conditions.field_name(row, kind)
  rescue
    _error -> nil
  end

  @doc "Each of `test`'s condition rows that is a map, with its index in key order."
  @spec condition_rows(map()) :: [{map(), non_neg_integer()}]
  def condition_rows(test) do
    test
    |> Map.get(:conditions)
    |> TestDocument.condition_rows()
    |> Enum.filter(&is_map/1)
    |> Enum.with_index()
  end

  @doc "The `{{NAME}}` variables a value names, at any depth."
  @spec variables_in(term()) :: [String.t()]
  def variables_in(value) when is_binary(value), do: VariablePlaceholders.extract_variables(value)

  def variables_in(%{} = map),
    do: map |> Map.values() |> Enum.flat_map(&variables_in/1) |> Enum.uniq()

  def variables_in(list) when is_list(list),
    do: list |> Enum.flat_map(&variables_in/1) |> Enum.uniq()

  def variables_in(_other), do: []

  # Without a name: each name of the kind, with its tests.
  defp names(tests, kind, limit) do
    pairs = for test <- tests, name <- names_in(test, kind), do: {name, test}

    rows =
      pairs
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {name, tests} ->
        tests = Enum.uniq_by(tests, & &1.id)
        %{name: name, tests: length(tests), enabled: Enum.count(tests, & &1.enabled)}
      end)
      |> Enum.sort_by(&{-&1.tests, &1.name})

    %{
      kind: kind,
      names: Enum.take(rows, limit),
      count: length(rows),
      truncated: length(rows) > limit
    }
  end

  defp names_in(test, "host") do
    pinned = if test.host_pattern, do: [String.downcase(test.host_pattern)], else: ["(any host)"]

    rows =
      for {row, _index} <- condition_rows(test),
          row["type"] == "host",
          pattern = Conditions.host_pattern(row),
          pattern != "",
          do: String.downcase(pattern)

    Enum.uniq(pinned ++ rows)
  end

  defp names_in(test, "path") do
    for {row, _index} <- condition_rows(test),
        row["type"] in ["path", "url"],
        pattern = Conditions.host_pattern(row),
        pattern != "",
        uniq: true,
        do: "#{row["operator"] || "equals"} #{pattern}"
  end

  defp names_in(test, "header") do
    rows =
      for {row, _index} <- condition_rows(test),
          TestMasking.keyed_kind(row["type"]) == :header,
          name = field_of(row, :header),
          is_binary(name),
          do: name

    (rows ++ Map.keys(test.response_headers || %{}) ++ Map.keys(test.request_headers || %{}))
    |> Enum.map(&String.downcase(to_string(&1)))
    |> Enum.uniq()
  end

  defp names_in(test, "query") do
    rows =
      for {row, _index} <- condition_rows(test),
          TestMasking.keyed_kind(row["type"]) == :query,
          name = field_of(row, :query),
          is_binary(name),
          do: name

    (rows ++ Map.keys(test.query_params || %{}))
    |> Enum.map(&String.downcase(to_string(&1)))
    |> Enum.uniq()
  end

  defp names_in(test, "variable"),
    do: variables_in([test.host_pattern, test.conditions, test.assertions])

  defp names_in(test, "environment"),
    do: if(test.environment_id, do: [to_string(test.environment_id)], else: [])

  defp names_in(test, "label"),
    do: (test.labels || %{}) |> Map.keys() |> Enum.map(&to_string/1)
end
