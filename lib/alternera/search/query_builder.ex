defmodule Alternera.Search.QueryBuilder do
  @moduledoc """
  Builds Ash queries from advanced search query structures, and holds the
  simple filter functions the monitor tabs and MCP tools share.

  Two halves:

  * The advanced-search walker (`build_query/3`, `validate_query/2`). It
    descends a query structure — nested groups with
    AND/OR combinators, NOT flags and enabled toggles — and hands each
    enabled condition to a `Alternera.Search.FieldCatalogue`, which
    knows the resource's fields. The 1- and 2-arity entry points default
    to `Alternera.Search.Fields.HttpExchange`, the catalogue for HTTP
    exchanges; a search over another resource passes its own catalogue.
  * The simple filters (`apply_url_filter/2`, `apply_status_filter/2`,
    `apply_body_size_filter/3`, …): one function per filter box, plus the
    parsers and validators behind them. These address the HTTP exchange
    resource by attribute name and are used by SearchLive's simple mode,
    the monitor tabs and the MCP proxy tools.

  The generic condition primitives a catalogue composes (uuid, string,
  enum, numeric, boolean fields) live in `Alternera.Search.FieldOps`.

  NOTE: The walker works with Ash's filter syntax and handles basic
  conditions and simple grouping. For complex nested AND/OR logic, further
  refinement may be needed.
  """

  import Ash.Query
  import Ash.Expr

  require Logger

  alias Alternera.MaskedSearch
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.QueryFilters
  alias Alternera.Search.FieldOps
  alias Alternera.Search.Fields
  alias Alternera.Search.QueryValidator

  # The jsonb header columns the simple `headers` filter and the all-fields
  # scan read: the headers as recorded and those a reverse site dropped
  # from the client's request, which are the client's headers too
  # (`http_exchanges.dropped_request_headers`). The advanced builder's
  # header fields live in `Alternera.Search.Fields.HttpExchange`.
  @header_columns [
    Ash.Expr.ref(:request_headers),
    Ash.Expr.ref(:response_headers),
    Ash.Expr.ref(:dropped_request_headers)
  ]

  @doc """
  The load-test correlation tag fields of the HTTP exchange catalogue, as
  field name -> request-header keys. See
  `Alternera.Search.Fields.HttpExchange.load_test_tag_headers/0`.
  """
  defdelegate load_test_tag_headers, to: Fields.HttpExchange

  @doc """
  Builds an Ash query from a query structure over the HTTP exchange
  catalogue. See `build_query/3`.
  """
  def build_query(base_query, query_structure),
    do: build_query(base_query, query_structure, Fields.HttpExchange)

  @doc """
  Builds an Ash query from a query structure.

  The first argument can be either:
  - An Ash resource module (like `HttpExchange`)
  - An existing `Ash.Query` struct

  `catalogue` is the `Alternera.Search.FieldCatalogue` that validates
  the structure's fields and applies each condition.
  """
  def build_query(base_query, nil, _catalogue) do
    {:ok, ensure_query(base_query)}
  end

  def build_query(base_query, query_structure, catalogue) when is_map(query_structure) do
    Logger.debug(
      "[QueryBuilder] Starting build_query with structure: #{inspect(query_structure)}"
    )

    case validate_query(query_structure, catalogue) do
      {:ok, :valid} ->
        Logger.debug("[QueryBuilder] Query structure validated")
        # Ensure we have an Ash.Query struct
        query = ensure_query(base_query)
        Logger.debug("[QueryBuilder] Base query created, applying conditions...")
        # Apply conditions sequentially based on combinator
        query = apply_conditions(query, query_structure, catalogue)
        Logger.debug("[QueryBuilder] Conditions applied, returning query")
        {:ok, query}

      {:error, errors} ->
        Logger.error("[QueryBuilder] Validation failed: #{inspect(errors)}")
        {:error, "Validation failed: #{inspect(errors)}"}
    end
  rescue
    e ->
      Logger.error("Failed to build query: #{inspect(e)}")
      {:error, "Failed to build query: #{Exception.message(e)}"}
  end

  # Helper to ensure we have an Ash.Query struct
  defp ensure_query(%Ash.Query{} = query) do
    Logger.debug("[QueryBuilder] ensure_query: already an Ash.Query")
    query
  end

  defp ensure_query(resource) when is_atom(resource) do
    # Create an Ash.Query from the resource module
    Logger.debug(
      "[QueryBuilder] ensure_query: creating Ash.Query from resource #{inspect(resource)}"
    )

    query = Ash.Query.new(resource)
    Logger.debug("[QueryBuilder] ensure_query: created query #{inspect(query)}")
    query
  end

  @doc """
  Validates a query structure against the HTTP exchange catalogue. See
  `validate_query/2`.
  """
  def validate_query(query_structure), do: validate_query(query_structure, Fields.HttpExchange)

  @doc """
  Validates a query structure: the combinator, that `conditions` is a list,
  and that every condition names an operator and a field the catalogue's
  `valid_field?/1` accepts, and that the tree is no larger than
  `QueryValidator.max_conditions/0`.
  """
  def validate_query(query_structure, catalogue) do
    errors = []

    # Validate combinator
    errors =
      case query_structure["combinator"] do
        c when c in ["and", "or", nil] ->
          errors

        invalid ->
          ["Invalid combinator: #{invalid}. Must be 'and' or 'or'" | errors]
      end

    # Validate conditions
    errors =
      case query_structure["conditions"] do
        conditions when is_list(conditions) ->
          Enum.reduce(conditions, errors, fn condition, acc ->
            validate_condition(condition, catalogue) ++ acc
          end)

        nil ->
          errors

        _ ->
          ["Conditions must be a list" | errors]
      end

    errors =
      case QueryValidator.check_size(query_structure) do
        :ok -> errors
        {:error, message} -> [message | errors]
      end

    if errors == [] do
      {:ok, :valid}
    else
      {:error, Enum.reverse(errors)}
    end
  end

  # Apply conditions and groups to the query
  defp apply_conditions(query, query_structure, catalogue) do
    all_conditions = Map.get(query_structure, "conditions", [])
    all_groups = Map.get(query_structure, "groups", [])
    combinator = Map.get(query_structure, "combinator", "and")
    group_not = Map.get(query_structure, "not", false)

    # Filter out disabled conditions and groups
    conditions =
      Enum.filter(all_conditions, fn condition -> Map.get(condition, "enabled", true) end)

    groups = Enum.filter(all_groups, fn group -> Map.get(group, "enabled", true) end)

    Logger.debug(
      "[QueryBuilder] apply_conditions: #{length(all_conditions)} total conditions (#{length(conditions)} enabled), #{length(all_groups)} total groups (#{length(groups)} enabled), combinator=#{combinator}, not=#{group_not}"
    )

    # Apply conditions based on combinator type
    result_query = apply_conditions_with_combinator(query, conditions, combinator, catalogue)

    # Apply nested groups (if any)
    result_query_with_groups =
      apply_nested_groups(result_query, groups, query.resource, combinator, catalogue)

    # Apply NOT to the entire result if needed
    apply_group_negation(result_query_with_groups, group_not, query.resource)
  end

  # Apply conditions using AND combinator (sequential chaining)
  defp apply_conditions_with_combinator(query, conditions, "and", catalogue) do
    Enum.reduce(conditions, query, fn condition, acc_query ->
      apply_single_condition(acc_query, condition, catalogue)
    end)
  end

  # Apply conditions using OR combinator
  defp apply_conditions_with_combinator(query, [], "or", _catalogue), do: query

  defp apply_conditions_with_combinator(query, [single], "or", catalogue) do
    apply_single_condition(query, single, catalogue)
  end

  defp apply_conditions_with_combinator(query, [first | rest], "or", catalogue) do
    initial_query = apply_single_condition(query, first, catalogue)

    Enum.reduce(rest, initial_query, fn condition, acc_query ->
      temp_query = apply_single_condition(fresh_query(query), condition, catalogue)
      combine_query_filters(acc_query, temp_query.filter, :or)
    end)
  end

  # Unknown combinator defaults to AND
  defp apply_conditions_with_combinator(query, conditions, combinator, catalogue) do
    Logger.warning("[QueryBuilder] Unknown combinator: #{combinator}, defaulting to AND")
    apply_conditions_with_combinator(query, conditions, "and", catalogue)
  end

  # An empty query on the same resource for a sub-expression (an OR branch,
  # a nested group, a negation, a bar alternative) that keeps the
  # masked-search gate `gate_masked_search/2` or `search_stored_values/1`
  # put on the query. Without it a sensitive condition in a sub-expression
  # reads no gate and raises (`masked_config/1`), failing the whole search.
  defp fresh_query(%Ash.Query{resource: resource, context: context}) do
    case context do
      %{masked_search: cfg} ->
        resource |> Ash.Query.new() |> Ash.Query.put_context(:masked_search, cfg)

      _ ->
        Ash.Query.new(resource)
    end
  end

  # Combine a new filter into a query using the specified operation
  defp combine_query_filters(query, nil, _op), do: query
  defp combine_query_filters(query, false, _op), do: query

  defp combine_query_filters(query, new_filter, op) do
    updated_filter = merge_filters(query.filter, new_filter, op)
    %{query | filter: updated_filter}
  end

  # Merge two filters with the given operation
  defp merge_filters(nil, new_filter, _op), do: new_filter
  defp merge_filters(false, new_filter, _op), do: new_filter

  defp merge_filters(existing, new_filter, op) do
    case Ash.Filter.add_to_filter(existing, new_filter, op, %{}, %{}, %{}) do
      {:ok, combined} ->
        combined

      {:error, error} ->
        Logger.error("[QueryBuilder] Failed to combine filters with #{op}: #{inspect(error)}")
        existing
    end
  end

  # Apply nested groups to the query
  defp apply_nested_groups(query, [], _resource, _combinator, _catalogue), do: query

  defp apply_nested_groups(query, groups, _resource, combinator, catalogue) do
    Logger.debug("[QueryBuilder] Processing #{length(groups)} nested groups")
    combine_op = if combinator == "or", do: :or, else: :and

    Enum.reduce(groups, query, fn group, acc_query ->
      group_query = apply_conditions(fresh_query(query), group, catalogue)
      combine_query_filters(acc_query, group_query.filter, combine_op)
    end)
  end

  # Apply NOT negation to the entire filter if needed
  defp apply_group_negation(query, false, _resource), do: query

  defp apply_group_negation(query, true, _resource) do
    case query.filter do
      nil ->
        Logger.warning("[QueryBuilder] Trying to negate empty filter, skipping NOT")
        query

      false ->
        Logger.warning("[QueryBuilder] Trying to negate false filter, skipping NOT")
        query

      filter_expr ->
        Logger.debug("[QueryBuilder] Applying NOT to filter")

        query
        |> fresh_query()
        |> Ash.Query.filter(not (^filter_expr))
    end
  end

  # Apply a single condition to the query - the catalogue dispatches on the
  # field name.
  defp apply_single_condition(query, condition, catalogue) do
    field = condition["field"]
    operator = condition["operator"]
    value = condition["value"]
    negate = condition["not"] || false

    Logger.debug(
      "[QueryBuilder] Applying condition: field=#{field}, operator=#{operator}, value=#{inspect(value)}, negate=#{negate}"
    )

    case or_terms(operator, value) do
      [] ->
        catalogue.apply_condition(query, field, operator, value, negate)

      terms ->
        apply_alternatives(query, field, terms, FieldOps.negated?(operator, negate), catalogue)
    end
  end

  # The alternatives a `contains` / `not_contains` value spells with `|`, the
  # separator the simple form's boxes read (`parse_or_terms/1`). Empty unless
  # the value is a string that yields at least two terms, so a bar-free value
  # takes the catalogue's own path untouched.
  defp or_terms(operator, value)
       when operator in ["contains", "not_contains"] and is_binary(value) do
    if String.contains?(value, "|") do
      case parse_or_terms(value) do
        [_, _ | _] = terms -> terms
        _ -> []
      end
    else
      []
    end
  end

  defp or_terms(_operator, _value), do: []

  # Each term runs as its own positive `contains` condition on the same field
  # and the branches are ORed, the way the OR combinator joins conditions.
  # A negated bar value is then `not (a or b)`: in SQL that is NULL, not
  # true, for a row whose column is NULL, so "does not contain a|b" drops
  # the rows where the field is empty — unlike the single-term negative forms
  # in `FieldOps`, which spell out the null case and keep them.
  defp apply_alternatives(query, field, terms, negated?, catalogue) do
    resource = query.resource

    [first | rest] =
      Enum.map(terms, fn term ->
        catalogue.apply_condition(fresh_query(query), field, "contains", term, false)
      end)

    combined =
      Enum.reduce(rest, first, fn branch, acc ->
        combine_query_filters(acc, branch.filter, :or)
      end)

    case combined.filter do
      # The catalogue has no `contains` for this field: a no-op, as one term
      # would be.
      nil ->
        query

      _ ->
        combined
        |> apply_group_negation(negated?, resource)
        |> then(&combine_query_filters(query, &1.filter, :and))
    end
  end

  # Validate a single condition
  defp validate_condition(condition, catalogue) do
    errors = []

    errors =
      if condition["field"] == nil or condition["field"] == "" do
        ["Condition must have a field" | errors]
      else
        if catalogue.valid_field?(condition["field"]) do
          errors
        else
          ["Invalid field: #{condition["field"]}" | errors]
        end
      end

    errors =
      if condition["operator"] == nil or condition["operator"] == "" do
        ["Condition must have an operator" | errors]
      else
        errors
      end

    errors
  end

  @doc """
  The fields the HTTP exchange catalogue offers, with their configurations.
  See `supported_fields/1`.
  """
  defdelegate supported_fields, to: Fields.HttpExchange

  @doc """
  The fields a catalogue offers the condition-row UI, keyed by field name:
  `%{type: atom, operators: [atom], label: String.t, values: [String.t]}`
  (`values` for enums only).
  """
  @spec supported_fields(module()) :: %{String.t() => map()}
  def supported_fields(catalogue), do: catalogue.supported_fields()

  @operator_labels %{
    "eq" => "equals",
    "not_eq" => "not equals",
    "contains" => "contains",
    "not_contains" => "does not contain",
    "gt" => "greater than",
    "gte" => "greater than or equal",
    "lt" => "less than",
    "lte" => "less than or equal",
    "in" => "in",
    "not_in" => "not in"
  }

  @doc """
  Returns a human-readable label for an operator.
  """
  def operator_label(operator), do: Map.get(@operator_labels, operator, operator)

  # ============================================================================
  # Simple Filter Functions
  # ============================================================================
  #
  # These functions provide a simpler API for common filtering patterns,
  # used by SearchLive (simple mode) and MCP ProxyTools.
  # They accept a query and filter value, returning the modified query.

  @doc """
  Make every sensitive filter applied to `query` afterwards honour the
  tenant's masking — the header, query-param, body and whole-URL scans
  match the masked forms `Alternera.MaskedSearch` builds while
  `allow_filter_on_masked_data` is off. Call it once, before the filters, at
  every entry point that searches exchanges for a tenant.

  The gate fails CLOSED: building a sensitive predicate on a query that went
  through neither this nor `search_stored_values/1` raises, so a new entry
  point that forgets it is a loud error rather than a silent oracle — the
  very bug the setting exists to close.

  Key-existence conditions (`headers` / `query_params` with a key and no
  value) are not gated: a masked header is shown with its name and a hidden
  value, so whether the key is present reveals nothing the screen does not.
  """
  @spec gate_masked_search(Ash.Query.t() | module(), Alternera.DataMasker.scope()) ::
          Ash.Query.t()
  def gate_masked_search(query, tenant_id) do
    query
    |> Ash.Query.new()
    |> Ash.Query.put_context(:masked_search, MaskedSearch.config(tenant_id))
  end

  @doc """
  Deliberately search the stored values, masked or not — the explicit
  opposite of `gate_masked_search/2`, for callers that are not answering a
  viewer (tests of the filters themselves, internal lookups).
  """
  @spec search_stored_values(Ash.Query.t() | module()) :: Ash.Query.t()
  def search_stored_values(query) do
    query
    |> Ash.Query.new()
    |> Ash.Query.put_context(:masked_search, nil)
  end

  @doc """
  The masking configuration stored on the query by `gate_masked_search/2`
  (nil when the tenant's searches match stored values) or by
  `search_stored_values/1` (nil). A query that went through neither is a
  caller bug that would silently search raw values, so it raises.

  Public for the field catalogues (`Alternera.Search.Fields.*`), whose
  sensitive conditions read it the way this module's simple filters do.
  """
  @spec masked_config(Ash.Query.t() | term()) :: MaskedSearch.config() | nil
  def masked_config(%Ash.Query{context: %{masked_search: cfg}}), do: cfg

  def masked_config(query) do
    raise ArgumentError,
          "a header, query-param, body or whole-URL filter was built on a query that " <>
            "went through neither QueryBuilder.gate_masked_search/2 nor " <>
            "QueryBuilder.search_stored_values/1; searching it would match masked " <>
            "values. Query: #{inspect(query, limit: 3)}"
  end

  @doc """
  Filter by HTTP methods.

  ## Examples

      apply_method_filter(query, ["GET", "POST"])
      apply_method_filter(query, nil)  # no-op
  """
  def apply_method_filter(query, nil), do: query
  def apply_method_filter(query, ""), do: query
  def apply_method_filter(query, []), do: query

  def apply_method_filter(query, methods) when is_list(methods) do
    filter(query, method in ^methods)
  end

  @doc """
  Filter by URL content (case-insensitive partial match).

  Matches the URL *path* only — everything before the first `?`. Supports the
  OR operator with a `|` separator.

  ## Examples

      apply_url_filter(query, "example.com")
      apply_url_filter(query, "orders|payments")
  """
  def apply_url_filter(query, nil), do: query
  def apply_url_filter(query, ""), do: query

  def apply_url_filter(query, url_filter) do
    apply_url_path_filter(query, parse_or_terms(url_filter), ref(:url))
  end

  @doc "See `Proxy.QueryFilters.apply_url_path_filter/3`."
  defdelegate apply_url_path_filter(query, terms, field_ref), to: QueryFilters

  @doc """
  The path portion of a URL — everything before the first `?`.

  The in-memory half of `apply_url_path_filter/3`, for live-streamed rows the
  monitor filters without a round trip. Both must agree or a row is admitted
  live and then vanishes on the next reload.

  ## Examples

      iex> QueryBuilder.url_path("https://example.com/a?q=b")
      "https://example.com/a"
  """
  def url_path(url) when is_binary(url), do: url |> :binary.split("?") |> hd()
  def url_path(_url), do: ""

  @doc """
  Filter by status code or range.

  Supports `|` for OR between multiple terms.

  - Exact codes: "200", "404"
  - Ranges: "2xx", "3xx", "4xx", "5xx"
  - OR: "200|404", "2xx|500"

  Note: `"5xx"` matches all codes ≥ 500 with no upper bound.

  ## Examples

      apply_status_filter(query, "200")
      apply_status_filter(query, "2xx")
      apply_status_filter(query, "200|404|5xx")
  """
  def apply_status_filter(query, nil), do: query
  def apply_status_filter(query, ""), do: query

  def apply_status_filter(query, status_filter) do
    terms =
      status_filter
      |> String.split("|")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    case terms do
      [] ->
        query

      [single] ->
        apply_single_status_term(query, single)

      terms ->
        [first | rest] = terms
        initial = build_status_term_expr(first)

        combined =
          Enum.reduce(rest, initial, fn term, acc ->
            term_expr = build_status_term_expr(term)
            expr(^acc or ^term_expr)
          end)

        filter(query, ^combined)
    end
  end

  defp apply_single_status_term(query, code) do
    filter(query, ^build_status_term_expr(code))
  end

  defp build_status_term_expr("2xx"), do: expr(status_code >= 200 and status_code < 300)
  defp build_status_term_expr("3xx"), do: expr(status_code >= 300 and status_code < 400)
  defp build_status_term_expr("4xx"), do: expr(status_code >= 400 and status_code < 500)
  defp build_status_term_expr("5xx"), do: expr(status_code >= 500)

  defp build_status_term_expr(code) do
    case Integer.parse(code) do
      {code_int, ""} ->
        expr(status_code == ^code_int)

      _ ->
        Logger.warning("[QueryBuilder] Invalid status filter term, skipping: #{inspect(code)}")
        expr(false)
    end
  end

  @doc """
  Filter by header content (searches both request and response headers).

  Supports OR operator with `|` separator.

  ## Examples

      apply_headers_filter(query, "content-type")
      apply_headers_filter(query, "json|xml")
  """
  def apply_headers_filter(query, nil), do: query
  def apply_headers_filter(query, ""), do: query

  def apply_headers_filter(query, search_str) do
    case parse_or_terms(search_str) do
      [] ->
        query

      terms ->
        filter(query, ^any_term(terms, &headers_ilike(query, @header_columns, &1), true))
    end
  end

  @doc """
  Filter by query parameter content.

  Supports OR operator with `|` separator.

  ## Examples

      apply_query_params_filter(query, "user_id")
      apply_query_params_filter(query, "token|key")
  """
  def apply_query_params_filter(query, nil), do: query
  def apply_query_params_filter(query, ""), do: query

  def apply_query_params_filter(query, search_str) do
    case parse_or_terms(search_str) do
      [] -> query
      terms -> filter(query, ^any_term(terms, &params_ilike(query, &1), true))
    end
  end

  @doc """
  Filter by body content (searches both request and response bodies).

  Supports OR operator with `|` separator.

  ## Examples

      apply_body_filter(query, "error")
      apply_body_filter(query, "success|created")
  """
  def apply_body_filter(query, nil), do: query
  def apply_body_filter(query, ""), do: query

  def apply_body_filter(query, search_str) do
    case parse_or_terms(search_str) do
      [] -> query
      terms -> filter(query, ^any_term(terms, &bodies_ilike(query, &1), false))
    end
  end

  @doc """
  Filter across all searchable fields (URL, method, headers, bodies).

  Supports OR operator with `|` separator.

  ## Examples

      apply_all_filter(query, "error")
      apply_all_filter(query, "api|graphql")
  """
  def apply_all_filter(query, nil), do: query
  def apply_all_filter(query, ""), do: query

  def apply_all_filter(query, search_str) do
    case parse_or_terms(search_str) do
      [] ->
        query

      terms ->
        # The URL is matched whole here, query string included, so the values
        # of masked query params are blanked in it first (MaskedSearch.ash_url).
        # The URL a pipeline sent the request to (`forwarded_url`, NULL on an
        # exchange no pipeline moved) is matched the same way.
        url = MaskedSearch.ash_url(masked_config(query), Ash.Expr.ref(:url))

        forwarded_url =
          MaskedSearch.ash_url(masked_config(query), Ash.Expr.ref(:forwarded_url))

        filter(
          query,
          ^any_term(
            terms,
            fn p ->
              expr(
                fragment("? ILIKE ?", method, ^p) or fragment("? ILIKE ?", ^url, ^p) or
                  fragment("? ILIKE ?", ^forwarded_url, ^p) or
                  ^headers_ilike(query, @header_columns, p) or ^bodies_ilike(query, p)
              )
            end,
            false
          )
        )
    end
  end

  # OR of `build.(like_pattern)` over the terms. Header and query-param scans
  # have always downcased the term (`downcase?`); body and all-fields scans
  # have not. Neither matters to ILIKE, which folds case itself.
  defp any_term([first | rest], build, downcase?) do
    Enum.reduce(rest, build.(like_term(first, downcase?)), fn term, acc ->
      expr(^acc or ^build.(like_term(term, downcase?)))
    end)
  end

  defp like_term(term, true), do: "%#{String.downcase(escape_like_pattern(term))}%"
  defp like_term(term, false), do: "%#{escape_like_pattern(term)}%"

  # Any of the header-shaped columns ILIKE the pattern, matched against its
  # masked form (MaskedSearch).
  defp headers_ilike(query, [first | rest], pattern) do
    cfg = masked_config(query)
    match = &MaskedSearch.ash_json_ilike(cfg, &1, :headers, pattern)

    Enum.reduce(rest, match.(first), fn column, acc -> expr(^acc or ^match.(column)) end)
  end

  # `query_params` ILIKE the pattern, matched against its masked form.
  defp params_ilike(query, pattern) do
    MaskedSearch.ash_json_ilike(
      masked_config(query),
      Ash.Expr.ref(:query_params),
      :query_params,
      pattern
    )
  end

  # Either text body ILIKE the pattern, matched against its masked form.
  defp bodies_ilike(query, pattern) do
    cfg = masked_config(query)

    expr(
      ^MaskedSearch.ash_body_ilike(cfg, Ash.Expr.ref(:request_text_body), pattern) or
        ^MaskedSearch.ash_body_ilike(cfg, Ash.Expr.ref(:response_text_body), pattern)
    )
  end

  @doc """
  Filter by response time range in milliseconds.

  ## Examples

      apply_response_time_filter(query, 100, 500)  # 100-500ms
      apply_response_time_filter(query, 100, nil)  # >= 100ms
      apply_response_time_filter(query, nil, 500)  # <= 500ms
  """
  def apply_response_time_filter(query, nil, nil), do: query
  def apply_response_time_filter(query, "", ""), do: query

  def apply_response_time_filter(query, min, max) do
    min_ms = parse_integer_value(min)
    max_ms = parse_integer_value(max)

    # Convert ms input to µs for comparison against response_time_us
    min_us = if min_ms, do: min_ms * 1000
    max_us = if max_ms, do: max_ms * 1000

    query =
      if min_us do
        filter(query, response_time_us >= ^min_us)
      else
        query
      end

    if max_us do
      filter(query, response_time_us <= ^max_us)
    else
      query
    end
  end

  @doc """
  Filter by request or response body size.

  Supports `&` for AND (range queries) and `>=`/`<=` operators.

  ## Examples

      apply_body_size_filter(query, :request_body_size, ">100KB")
      apply_body_size_filter(query, :response_body_size, ">=1MB")
      apply_body_size_filter(query, :request_body_size, ">100KB&<1MB")
  """
  def apply_body_size_filter(query, _field, nil), do: query
  def apply_body_size_filter(query, _field, ""), do: query

  def apply_body_size_filter(query, field, size_filter) do
    conditions = parse_size_conditions(size_filter)

    Enum.reduce(conditions, query, fn
      {:ok, operator, size}, q -> apply_size_comparison(q, field, operator, size)
      :error, q -> q
    end)
  end

  defp apply_size_comparison(query, :request_body_size, :gt, size),
    do: filter(query, request_body_size > ^size)

  defp apply_size_comparison(query, :request_body_size, :gte, size),
    do: filter(query, request_body_size >= ^size)

  defp apply_size_comparison(query, :request_body_size, :lt, size),
    do: filter(query, request_body_size < ^size)

  defp apply_size_comparison(query, :request_body_size, :lte, size),
    do: filter(query, request_body_size <= ^size)

  defp apply_size_comparison(query, :request_body_size, :eq, size),
    do: filter(query, request_body_size == ^size)

  defp apply_size_comparison(query, :response_body_size, :gt, size),
    do: filter(query, response_body_size > ^size)

  defp apply_size_comparison(query, :response_body_size, :gte, size),
    do: filter(query, response_body_size >= ^size)

  defp apply_size_comparison(query, :response_body_size, :lt, size),
    do: filter(query, response_body_size < ^size)

  defp apply_size_comparison(query, :response_body_size, :lte, size),
    do: filter(query, response_body_size <= ^size)

  defp apply_size_comparison(query, :response_body_size, :eq, size),
    do: filter(query, response_body_size == ^size)

  defp apply_size_comparison(query, _field, _op, _size), do: query

  @doc """
  Filter by date range.

  ## Examples

      apply_date_range_filter(query, ~U[2024-01-01 00:00:00Z], ~U[2024-01-31 23:59:59Z])
      apply_date_range_filter(query, from_datetime, nil)  # from date onwards
  """
  def apply_date_range_filter(query, nil, nil), do: query

  def apply_date_range_filter(query, from_date, to_date) do
    query =
      if from_date do
        from_id = UUIDv7.from_datetime(from_date)
        filter(query, id >= ^from_id)
      else
        query
      end

    if to_date do
      to_date = round_up_to_end_of_minute(to_date)
      to_id = UUIDv7.upper_bound(to_date)
      filter(query, id <= ^to_id)
    else
      query
    end
  end

  @doc """
  Filter by client protocol version.

  ## Examples

      apply_client_protocol_filter(query, "http1")   # HTTP/1.0 or HTTP/1.1
      apply_client_protocol_filter(query, "http2")   # HTTP/2
      apply_client_protocol_filter(query, "HTTP/2")  # exact match
  """
  def apply_client_protocol_filter(query, nil), do: query
  def apply_client_protocol_filter(query, ""), do: query

  def apply_client_protocol_filter(query, protocol) do
    case protocol do
      "http1" ->
        filter(query, client_protocol in ["HTTP/1.0", "HTTP/1.1"])

      "http2" ->
        filter(query, client_protocol in ["HTTP/2", "HTTP/2.0"])

      "none" ->
        filter(query, is_nil(client_protocol) or client_protocol == "")

      _ ->
        filter(query, client_protocol == ^protocol)
    end
  end

  @doc """
  Filter by server protocol version.

  ## Examples

      apply_protocol_filter(query, "http1")   # HTTP/1.0 or HTTP/1.1
      apply_protocol_filter(query, "http2")   # HTTP/2
  """
  def apply_protocol_filter(query, nil), do: query
  def apply_protocol_filter(query, ""), do: query

  def apply_protocol_filter(query, protocol) do
    case protocol do
      "http1" ->
        filter(query, upstream_protocol in ["HTTP/1.0", "HTTP/1.1"])

      "http2" ->
        filter(query, upstream_protocol == "HTTP/2")

      "none" ->
        filter(query, is_nil(upstream_protocol) or upstream_protocol == "")

      _ ->
        query
    end
  end

  @doc """
  Filter by traffic direction (feature 026: reverse-proxy support).

  `http_exchanges.direction` is `:forward` (outbound/explicit proxy) or
  `:reverse` (inbound traffic recorded by the reverse-proxy ingress). The
  reverse case is confined by the partial index
  `http_exchanges_reverse_direction_idx` (`WHERE direction = 'reverse'`).
  Unknown values are ignored rather than raised so a stale URL param can
  never break the monitor query.

  ## Examples

      apply_direction_filter(query, "forward")   # outbound only
      apply_direction_filter(query, "reverse")   # inbound only
      apply_direction_filter(query, "")          # all traffic
  """
  def apply_direction_filter(query, nil), do: query
  def apply_direction_filter(query, ""), do: query

  def apply_direction_filter(query, "forward"), do: filter(query, direction == :forward)
  def apply_direction_filter(query, "reverse"), do: filter(query, direction == :reverse)

  def apply_direction_filter(query, other) do
    Logger.warning("[QueryBuilder] Ignoring unknown direction filter value: #{inspect(other)}")
    query
  end

  @doc """
  Filter exchanges by termination (feature 038).

      apply_termination_filter(query, "completed")    # NULL — the exchange completed
      apply_termination_filter(query, "terminated")   # any of the four kinds
      apply_termination_filter(query, "client_aborted")  # exact
      apply_termination_filter(query, "")                # all traffic

  A NULL termination is a row recorded before the feature and reads as
  delivered everywhere — including here.
  """
  def apply_termination_filter(query, nil), do: query
  def apply_termination_filter(query, ""), do: query

  def apply_termination_filter(query, "completed"),
    do: filter(query, is_nil(termination))

  def apply_termination_filter(query, "terminated"),
    do: filter(query, not is_nil(termination))

  def apply_termination_filter(query, "client_aborted"),
    do: filter(query, termination == :client_aborted)

  def apply_termination_filter(query, "upstream_aborted"),
    do: filter(query, termination == :upstream_aborted)

  def apply_termination_filter(query, "proxy_refused"),
    do: filter(query, termination == :proxy_refused)

  def apply_termination_filter(query, "proxy_error"),
    do: filter(query, termination == :proxy_error)

  def apply_termination_filter(query, other) do
    Logger.warning("[QueryBuilder] Ignoring unknown termination filter value: #{inspect(other)}")
    query
  end

  @doc """
  Filter exchanges by what happened to the upstream (`http_exchanges.upstream`).

      apply_upstream_filter(query, "called")      # it answered, its response went out
      apply_upstream_filter(query, "not_called")  # answered without contacting it
      apply_upstream_filter(query, "failed")      # unreachable, timed out, reset, closed
      apply_upstream_filter(query, "replaced")    # it answered, a pipeline replaced it
      apply_upstream_filter(query, "")            # all traffic

  A row recorded before the column, or one the client or the proxy ended
  otherwise, has NULL and matches only "all". Unknown values are ignored
  rather than raised so a stale URL param can never break the monitor query.
  """
  @upstream_values ~w(called not_called failed replaced)

  def apply_upstream_filter(query, nil), do: query
  def apply_upstream_filter(query, ""), do: query

  def apply_upstream_filter(query, value) when value in @upstream_values,
    do: filter(query, upstream == ^value)

  def apply_upstream_filter(query, other) do
    Logger.warning("[QueryBuilder] Ignoring unknown upstream filter value: #{inspect(other)}")
    query
  end

  @doc """
  Filter exchanges by whether a pipeline's On error ran (`http_exchanges.on_error`).

      apply_on_error_filter(query, "any")       # it ran, answered or not
      apply_on_error_filter(query, "answered")  # it answered the error
      apply_on_error_filter(query, "ran")       # it ran and did not answer
      apply_on_error_filter(query, "")          # all traffic

  Unknown values are ignored, as for `apply_upstream_filter/2`.
  """
  def apply_on_error_filter(query, nil), do: query
  def apply_on_error_filter(query, ""), do: query
  def apply_on_error_filter(query, "any"), do: filter(query, not is_nil(on_error))

  def apply_on_error_filter(query, value) when value in ["answered", "ran"],
    do: filter(query, on_error == ^value)

  def apply_on_error_filter(query, other) do
    Logger.warning("[QueryBuilder] Ignoring unknown on_error filter value: #{inspect(other)}")
    query
  end

  @doc """
  Filter exchanges, or pipeline executions, by the environment they ran in
  (`environment_id`, `Proxy.RequestEnvironment`).

      apply_environment_filter(query, "none")   # ran in no environment
      apply_environment_filter(query, env_id)   # ran in that environment
      apply_environment_filter(query, "")       # all traffic

  A value that is neither is ignored, as for `apply_upstream_filter/2`.
  """
  def apply_environment_filter(query, value) when value in [nil, ""], do: query
  def apply_environment_filter(query, "none"), do: filter(query, is_nil(environment_id))

  def apply_environment_filter(query, value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} ->
        filter(query, environment_id == ^id)

      :error ->
        Logger.warning(
          "[QueryBuilder] Ignoring unknown environment filter value: #{inspect(value)}"
        )

        query
    end
  end

  @doc """
  Filter exchanges by the simulation run they belong to
  (`http_exchanges.simulation_run_id`).

      apply_simulation_filter(query, "only")     # of any run
      apply_simulation_filter(query, "without")  # ordinary traffic
      apply_simulation_filter(query, run_id)     # of that run
      apply_simulation_filter(query, "")         # all traffic

  A value that is none of these is ignored, as for `apply_upstream_filter/2`.
  """
  def apply_simulation_filter(query, value) do
    case parse_simulation_filter(value) do
      :all ->
        query

      :only ->
        filter(query, not is_nil(simulation_run_id))

      :without ->
        filter(query, is_nil(simulation_run_id))

      {:run, id} ->
        filter(query, simulation_run_id == ^id)

      :error ->
        Logger.warning(
          "[QueryBuilder] Ignoring unknown simulation filter value: #{inspect(value)}"
        )

        query
    end
  end

  @doc """
  What a simulation filter's value asks for. The one reading of it: the
  query above and the monitor's match of a live row both go by it.
  """
  @spec parse_simulation_filter(term()) ::
          :all | :only | :without | {:run, String.t()} | :error
  def parse_simulation_filter(value) when value in [nil, ""], do: :all
  def parse_simulation_filter("only"), do: :only
  def parse_simulation_filter("without"), do: :without

  # The size: `cast/1` also takes any 16 bytes for a raw uuid.
  def parse_simulation_filter(value) when is_binary(value) and byte_size(value) == 36 do
    with {:ok, id} <- Ecto.UUID.cast(value), do: {:run, id}
  end

  def parse_simulation_filter(_value), do: :error

  @doc "See `Proxy.QueryFilters.apply_parent_exchange_filter/2`."
  defdelegate apply_parent_exchange_filter(query, value), to: QueryFilters

  @doc "See `Proxy.QueryFilters.apply_trace_filter/2`."
  defdelegate apply_trace_filter(query, value), to: QueryFilters

  @doc "See `Proxy.QueryFilters.apply_correlation_filter/3`; the query must have been gated."
  def apply_correlation_filter(query, value) when value in [nil, ""], do: query

  def apply_correlation_filter(query, value),
    do: QueryFilters.apply_correlation_filter(query, value, masked_config(query))

  @doc """
  Filter by request ID: one full UUID. See `apply_uuid_filter/3`.

  ## Examples

      apply_id_filter(query, "550e8400-e29b-41d4-a716-446655440000")
  """
  def apply_id_filter(query, id_filter), do: apply_uuid_filter(query, :id, id_filter)

  @doc "See `Proxy.QueryFilters.apply_uuid_filter/3`."
  defdelegate apply_uuid_filter(query, field, value), to: QueryFilters

  @doc """
  Filter by client (`Proxy.RecordedClient`): each `|`-separated term
  matches the client's recorded name or its key (`client:<id>`,
  `subject:<issuer>:<subject>`), case-insensitively, anywhere in it.
  """
  def apply_client_filter(query, nil), do: query
  def apply_client_filter(query, ""), do: query

  def apply_client_filter(query, value) do
    case parse_or_terms(value) do
      [] ->
        query

      [first | rest] ->
        combined =
          Enum.reduce(rest, client_term(first), fn term, acc ->
            expr(^acc or ^client_term(term))
          end)

        filter(query, ^combined)
    end
  end

  defp client_term(term) do
    pattern = "%#{escape_like_pattern(term)}%"
    expr(ilike(client_name, ^pattern) or ilike(client_ref, ^pattern))
  end

  @doc """
  Filter by connection ID — matches either inbound or outbound connection ID (UUID).

  ## Examples

      apply_connection_id_filter(query, "550e8400-e29b-41d4-a716-446655440000")
  """
  def apply_connection_id_filter(query, nil), do: query
  def apply_connection_id_filter(query, ""), do: query

  def apply_connection_id_filter(query, id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        filter(query, inbound_connection_id == ^uuid or outbound_connection_id == ^uuid)

      # Matches nothing, like `apply_uuid_filter/3`: the field shows
      # `validate_uuid_filter/1`'s error, so the results must not ignore it.
      :error ->
        filter(query, false)
    end
  end

  @doc """
  Apply OR ILIKE filter for pre-parsed terms against an Ash field atom.

  Terms are escaped to prevent `%` and `_` from acting as wildcards in user input.
  Multiple terms are combined with OR logic.

  ## Examples

      apply_or_ilike_filter(query, ["foo", "bar"], :url)
  """
  def apply_or_ilike_filter(query, [], _field), do: query

  def apply_or_ilike_filter(query, [term], field) do
    pattern = "%#{escape_like_pattern(term)}%"
    filter(query, ilike(^ref(field), ^pattern))
  end

  def apply_or_ilike_filter(query, [first | rest], field) do
    initial = expr(ilike(^ref(field), ^"%#{escape_like_pattern(first)}%"))

    combined =
      Enum.reduce(rest, initial, fn term, acc ->
        expr(^acc or ilike(^ref(field), ^"%#{escape_like_pattern(term)}%"))
      end)

    filter(query, ^combined)
  end

  # ============================================================================
  # Parsing Utilities (Public)
  # ============================================================================

  @doc """
  Parse a body size filter string.

  Returns `{:ok, operator, size_in_bytes}` or `:error`.

  ## Examples

      parse_body_size(">100KB")  # {:ok, :gt, 102400}
      parse_body_size("<1MB")    # {:ok, :lt, 1048576}
      parse_body_size("500B")    # {:ok, :eq, 500}
  """
  @size_multipliers %{
    "B" => 1,
    "KB" => 1024,
    "MB" => 1024 * 1024,
    "GB" => 1024 * 1024 * 1024
  }

  def parse_body_size(nil), do: :error
  def parse_body_size(""), do: :error

  def parse_body_size(size_str) do
    case Regex.run(~r/^([<>]=?|=?)(\d+(?:\.\d+)?)\s*(B|KB|MB|GB)?$/i, String.trim(size_str)) do
      [_, op, num_str, unit] -> parse_body_size_components(op, num_str, unit)
      [_, op, num_str] -> parse_body_size_components(op, num_str, "")
      _ -> :error
    end
  end

  defp parse_body_size_components(op, num_str, unit) do
    case Float.parse(num_str) do
      {num, _} ->
        unit_key = if unit == "" or is_nil(unit), do: "B", else: String.upcase(unit)
        multiplier = Map.get(@size_multipliers, unit_key, 1)
        {:ok, parse_size_operator(op), round(num * multiplier)}

      _ ->
        :error
    end
  end

  defp parse_size_operator(">="), do: :gte
  defp parse_size_operator(">"), do: :gt
  defp parse_size_operator("<="), do: :lte
  defp parse_size_operator("<"), do: :lt
  defp parse_size_operator(_), do: :eq

  @doc "See `Proxy.QueryFilters.parse_or_terms/1`."
  defdelegate parse_or_terms(search_string), to: QueryFilters

  @doc """
  Parse a size filter string that may contain multiple AND conditions separated by `&`.

  Returns a list of `{:ok, operator, size_in_bytes}` tuples, or `[:error]` if any part fails.

  ## Examples

      parse_size_conditions(">100KB&<1MB")  # [{:ok, :gt, 102400}, {:ok, :lt, 1048576}]
      parse_size_conditions(">500KB")       # [{:ok, :gt, 512000}]
      parse_size_conditions("bad")          # [:error]
  """
  def parse_size_conditions(nil), do: []
  def parse_size_conditions(""), do: []

  def parse_size_conditions(size_str) do
    size_str
    |> String.split("&")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&parse_body_size/1)
  end

  @doc """
  Validate a size filter string. Returns `:ok` or `{:error, message}`.

  ## Examples

      validate_size_filter(">100KB")      # :ok
      validate_size_filter(">100KB&<1MB") # :ok
      validate_size_filter("bad")         # {:error, "Invalid format. Use: >100KB, >=1MB, <500KB, >100KB&<1MB"}
  """
  def validate_size_filter(nil), do: :ok
  def validate_size_filter(""), do: :ok

  def validate_size_filter(size_str) do
    conditions = parse_size_conditions(size_str)

    if conditions == [] or Enum.any?(conditions, &(&1 == :error)) do
      {:error, "Invalid format. Use: >100 (bytes), >100KB, >=1MB, <500KB, >100&<1MB"}
    else
      :ok
    end
  end

  @doc """
  Validate a UUID filter string. Returns `:ok` or `{:error, message}`.

  One full UUID as given; a fragment, a `|` list or surrounding whitespace
  is refused. `apply_uuid_filter/3` and `apply_connection_id_filter/2`
  apply the same rule, so a refused value matches no rows. The monitor
  tabs' own filters cast the raw value too, so this must not trim unless
  every client's filter does.

  ## Examples

      validate_uuid_filter("550e8400-e29b-41d4-a716-446655440000") # :ok
      validate_uuid_filter("")                                       # :ok
      validate_uuid_filter("not-a-uuid")                            # {:error, "Must be a valid UUID"}
  """
  def validate_uuid_filter(nil), do: :ok
  def validate_uuid_filter(""), do: :ok

  def validate_uuid_filter(id) do
    case Ecto.UUID.cast(id) do
      {:ok, _} -> :ok
      :error -> {:error, "Must be a valid UUID"}
    end
  end

  @doc """
  Parse an ISO 8601 datetime string.

  Returns `{:ok, datetime}` or `{:error, reason}`.

  ## Examples

      parse_datetime("2024-01-15T10:30:00Z")
      parse_datetime("2024-01-15T10:30:00")  # assumes UTC
  """
  def parse_datetime(nil), do: {:error, nil}
  def parse_datetime(""), do: {:error, :empty}

  def parse_datetime(datetime_str) do
    case DateTime.from_iso8601(datetime_str) do
      {:ok, dt, _offset} ->
        {:ok, dt}

      {:error, _} ->
        case NaiveDateTime.from_iso8601(datetime_str) do
          {:ok, naive_dt} ->
            {:ok, DateTime.from_naive!(naive_dt, "Etc/UTC")}

          {:error, _} ->
            {:error, :invalid_format}
        end
    end
  end

  # ============================================================================
  # Private Helpers for Simple Filters
  # ============================================================================

  defp parse_integer_value(nil), do: nil
  defp parse_integer_value(""), do: nil
  defp parse_integer_value(value) when is_integer(value), do: value

  defp parse_integer_value(str) when is_binary(str) do
    case Integer.parse(str) do
      {ms, _} -> ms
      _ -> nil
    end
  end

  # Round up datetime to end of minute (59 seconds, 999999 microseconds)
  # Only if the input had no seconds (second == 0)
  defp round_up_to_end_of_minute(%DateTime{second: 0, microsecond: {0, _}} = dt) do
    %{dt | second: 59, microsecond: {999_999, 6}}
  end

  defp round_up_to_end_of_minute(dt), do: dt

  @doc "See `Proxy.QueryFilters.escape_like_pattern/1`."
  defdelegate escape_like_pattern(value), to: QueryFilters
end
