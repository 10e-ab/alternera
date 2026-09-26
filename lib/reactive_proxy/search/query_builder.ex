defmodule ReactiveProxy.Search.QueryBuilder do
  @moduledoc """
  Builds Ash queries from advanced search query structures.

  NOTE: This is a simplified version that works with Ash's filter syntax.
  It handles basic conditions and simple grouping. For complex nested AND/OR logic,
  further refinement may be needed.
  """

  import Ash.Query
  import Ash.Expr
  require Logger

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Proxy.Streaming.Termination
  alias ReactiveProxy.Search.MaskedSearch

  # Load-test correlation tags, as search field -> the request-header keys
  # that carry them.
  #
  # The load-test runner stamps every request it makes with the Observatory
  # run it belongs to and the shape of the scenario that made it
  # (`load_test/support/common.exs`). Those are ordinary request headers, so
  # they were always reachable through the generic `headers` field — but only
  # by typing the key by hand. Giving them their own fields puts "Load Test
  # Run ID" in the field picker (paste a run uuid, done) and gives protocol
  # and size a value dropdown instead of a free-text box.
  #
  # `x-load-test-payload` is the historical spelling of what the Observatory
  # has always called "Size". The runner now sends `x-load-test-size`;
  # exchanges recorded before that still carry the old key, so both are
  # matched and old runs stay findable.
  @load_test_tag_headers %{
    "load_test_run_id" => ["x-load-test-run-id"],
    "load_test_protocol" => ["x-load-test-protocol"],
    "load_test_size" => ["x-load-test-size", "x-load-test-payload"],
    "load_test_scenario" => ["x-load-test-scenario"]
  }

  @doc """
  The load-test correlation tag fields, as field name -> request-header keys.

  Exposed so the runner-side header names and the search-side field names
  have one place to disagree loudly (see `load_test/support/common.exs`).
  """
  @spec load_test_tag_headers() :: %{String.t() => [String.t()]}
  def load_test_tag_headers, do: @load_test_tag_headers

  @doc """
  Builds an Ash query from a query structure.

  The first argument can be either:
  - An Ash resource module (like `HttpExchange`)
  - An existing `Ash.Query` struct
  """
  def build_query(base_query, nil) do
    {:ok, ensure_query(base_query)}
  end

  def build_query(base_query, query_structure) when is_map(query_structure) do
    Logger.debug(
      "[QueryBuilder] Starting build_query with structure: #{inspect(query_structure)}"
    )

    case validate_query(query_structure) do
      {:ok, :valid} ->
        Logger.debug("[QueryBuilder] Query structure validated")
        # Ensure we have an Ash.Query struct
        query = ensure_query(base_query)
        Logger.debug("[QueryBuilder] Base query created, applying conditions...")
        # Apply conditions sequentially based on combinator
        query = apply_conditions(query, query_structure)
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
  Validates a query structure.
  """
  def validate_query(query_structure) do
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
            validate_condition(condition) ++ acc
          end)

        nil ->
          errors

        _ ->
          ["Conditions must be a list" | errors]
      end

    if errors == [] do
      {:ok, :valid}
    else
      {:error, Enum.reverse(errors)}
    end
  end

  # Apply conditions and groups to the query
  defp apply_conditions(query, query_structure) do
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
    result_query = apply_conditions_with_combinator(query, conditions, combinator)

    # Apply nested groups (if any)
    result_query_with_groups =
      apply_nested_groups(result_query, groups, query.resource, combinator)

    # Apply NOT to the entire result if needed
    apply_group_negation(result_query_with_groups, group_not, query.resource)
  end

  # Apply conditions using AND combinator (sequential chaining)
  defp apply_conditions_with_combinator(query, conditions, "and") do
    Enum.reduce(conditions, query, fn condition, acc_query ->
      apply_single_condition(acc_query, condition)
    end)
  end

  # Apply conditions using OR combinator
  defp apply_conditions_with_combinator(query, [], "or"), do: query

  defp apply_conditions_with_combinator(query, [single], "or") do
    apply_single_condition(query, single)
  end

  defp apply_conditions_with_combinator(query, [first | rest], "or") do
    initial_query = apply_single_condition(query, first)

    Enum.reduce(rest, initial_query, fn condition, acc_query ->
      temp_query = apply_single_condition(Ash.Query.new(query.resource), condition)
      combine_query_filters(acc_query, temp_query.filter, :or)
    end)
  end

  # Unknown combinator defaults to AND
  defp apply_conditions_with_combinator(query, conditions, combinator) do
    Logger.warning("[QueryBuilder] Unknown combinator: #{combinator}, defaulting to AND")
    apply_conditions_with_combinator(query, conditions, "and")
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
  defp apply_nested_groups(query, [], _resource, _combinator), do: query

  defp apply_nested_groups(query, groups, resource, combinator) do
    Logger.debug("[QueryBuilder] Processing #{length(groups)} nested groups")
    combine_op = if combinator == "or", do: :or, else: :and

    Enum.reduce(groups, query, fn group, acc_query ->
      group_query = apply_conditions(Ash.Query.new(resource), group)
      combine_query_filters(acc_query, group_query.filter, combine_op)
    end)
  end

  # Apply NOT negation to the entire filter if needed
  defp apply_group_negation(query, false, _resource), do: query

  defp apply_group_negation(query, true, resource) do
    case query.filter do
      nil ->
        Logger.warning("[QueryBuilder] Trying to negate empty filter, skipping NOT")
        query

      false ->
        Logger.warning("[QueryBuilder] Trying to negate false filter, skipping NOT")
        query

      filter_expr ->
        Logger.debug("[QueryBuilder] Applying NOT to filter")

        Ash.Query.new(resource)
        |> Ash.Query.filter(not (^filter_expr))
    end
  end

  # Apply a single condition to the query - dispatches to field-specific handlers
  defp apply_single_condition(query, condition) do
    field = condition["field"]
    operator = condition["operator"]
    value = condition["value"]
    negate = condition["not"] || false

    Logger.debug(
      "[QueryBuilder] Applying condition: field=#{field}, operator=#{operator}, value=#{inspect(value)}, negate=#{negate}"
    )

    apply_field_condition(query, field, operator, value, negate)
  end

  # The two jsonb columns a header-shaped field scans: the main header maps
  # for `headers`, the trailer maps for `trailers`. Trailers are stored apart
  # from the headers they follow (RFC 9110 §6.5), so a `headers` condition
  # never sees them and they need a field of their own.
  @header_columns {Ash.Expr.ref(:request_headers), Ash.Expr.ref(:response_headers)}
  @trailer_columns {Ash.Expr.ref(:request_trailing_headers),
                    Ash.Expr.ref(:response_trailing_headers)}

  # Field-specific condition handlers - dispatch based on field name
  defp apply_field_condition(query, "id", operator, value, negate),
    do: apply_uuid_field(query, :id, operator, value, negate)

  # "exchange_id" was a second name for "id" and the builder offered both, so
  # it is in saved searches and bookmarked queries out there. It is gone from
  # `supported_fields/0` — the picker offers "id" alone — but a stored
  # structure that names it must still run rather than fail validation.
  defp apply_field_condition(query, "exchange_id", operator, value, negate),
    do: apply_uuid_field(query, :id, operator, value, negate)

  defp apply_field_condition(query, "proxy_user_id", operator, value, negate),
    do: apply_uuid_field(query, :proxy_user_id, operator, value, negate)

  defp apply_field_condition(query, "connection_id", operator, value, negate),
    do: apply_connection_id_field(query, operator, value, negate)

  # `contains` is the advanced builder's fuzzy operator, so on a URL it obeys
  # the same path-only rule as the filter box — see `apply_url_path_filter/3`.
  # `eq`/`not_eq` still address the whole stored value, query string included.
  defp apply_field_condition(query, "url", operator, value, negate)
       when operator in ["contains", "not_contains"] do
    matches = url_path_ilike(ref(:url), value)

    if operator == "not_contains" or negate do
      filter(query, not (^matches))
    else
      filter(query, ^matches)
    end
  end

  # `eq`/`not_eq` compare the whole URL; the values of masked query params
  # are blanked in it first, so a guessed value never equals the stored one.
  defp apply_field_condition(query, "url", operator, value, negate)
       when operator in ["eq", "not_eq"] do
    url = MaskedSearch.ash_url(masked(query), Ash.Expr.ref(:url))

    if negated?(operator, negate) do
      filter(query, is_nil(^url) or ^url != ^value)
    else
      filter(query, ^url == ^value)
    end
  end

  defp apply_field_condition(query, "url", operator, value, negate),
    do: apply_string_field(query, :url, operator, value, negate)

  defp apply_field_condition(query, "client_ip", operator, value, negate),
    do: apply_string_field(query, :client_ip, operator, value, negate)

  defp apply_field_condition(query, "method", operator, value, negate),
    do: apply_enum_field(query, :method, operator, value, negate)

  defp apply_field_condition(query, "client_protocol", operator, value, negate),
    do: apply_enum_field(query, :client_protocol, operator, value, negate)

  defp apply_field_condition(query, "upstream_protocol", operator, value, negate),
    do: apply_enum_field(query, :upstream_protocol, operator, value, negate)

  defp apply_field_condition(query, "status_code", operator, value, negate),
    do: apply_numeric_field(query, :status_code, operator, value, negate)

  # The field is labelled "Response Time (ms)" and the column is in
  # microseconds; convert the same way apply_response_time_filter/3 does for
  # the simple filter, so 500 means 500 ms on both paths.
  defp apply_field_condition(query, "response_time_us", operator, value, _negate),
    do: apply_numeric_comparison(query, :response_time_us, operator, milliseconds_to_us(value))

  defp apply_field_condition(query, "request_body_size", operator, value, _negate),
    do: apply_numeric_comparison(query, :request_body_size, operator, value)

  defp apply_field_condition(query, "response_body_size", operator, value, _negate),
    do: apply_numeric_comparison(query, :response_body_size, operator, value)

  defp apply_field_condition(query, "request_body", operator, value, negate),
    do: apply_body_field(query, :request_text_body, operator, value, negate)

  defp apply_field_condition(query, "response_body", operator, value, negate),
    do: apply_body_field(query, :response_text_body, operator, value, negate)

  defp apply_field_condition(query, "headers", operator, value, negate),
    do: apply_headers_field(query, operator, value, negate)

  defp apply_field_condition(query, "trailers", operator, value, negate),
    do: apply_headers_field(query, operator, value, negate, @trailer_columns)

  # Time to first byte is labelled in milliseconds like the total, and
  # converted the same way.
  defp apply_field_condition(query, "first_byte_response_time_us", operator, value, _negate),
    do:
      apply_numeric_comparison(
        query,
        :first_byte_response_time_us,
        operator,
        milliseconds_to_us(value)
      )

  defp apply_field_condition(query, "retry_count", operator, value, _negate),
    do: apply_numeric_comparison(query, :retry_count, operator, value)

  defp apply_field_condition(query, "response_delivered_bytes", operator, value, _negate),
    do: apply_numeric_comparison(query, :response_delivered_bytes, operator, value)

  defp apply_field_condition(query, "response_advertised_bytes", operator, value, _negate),
    do: apply_numeric_comparison(query, :response_advertised_bytes, operator, value)

  defp apply_field_condition(query, "test_assertion_failed", operator, value, negate),
    do: apply_boolean_field(query, :test_assertion_failed, operator, value, negate)

  defp apply_field_condition(query, "protocol_negotiated", operator, value, negate),
    do: apply_boolean_field(query, :protocol_negotiated, operator, value, negate)

  defp apply_field_condition(query, "http2_multiplexed", operator, value, negate),
    do: apply_boolean_field(query, :http2_multiplexed, operator, value, negate)

  defp apply_field_condition(query, "reverse_site_id", operator, value, negate),
    do: apply_uuid_field(query, :reverse_site_id, operator, value, negate)

  defp apply_field_condition(query, "alpn_protocol", operator, value, negate),
    do: apply_string_field(query, :alpn_protocol, operator, value, negate)

  defp apply_field_condition(query, "auth_method", operator, value, negate),
    do: apply_string_field(query, :auth_method, operator, value, negate)

  defp apply_field_condition(query, "auth_ip", operator, value, negate),
    do: apply_string_field(query, :auth_ip, operator, value, negate)

  defp apply_field_condition(query, field, operator, value, negate)
       when is_map_key(@load_test_tag_headers, field),
       do:
         apply_load_test_tag_field(
           query,
           Map.fetch!(@load_test_tag_headers, field),
           operator,
           value,
           negate
         )

  defp apply_field_condition(query, "query_params", operator, value, negate),
    do: apply_query_params_field(query, operator, value, negate)

  defp apply_field_condition(query, field, operator, value, negate)
       when field in ["proxy_user_name", "proxy_user"],
       do: apply_proxy_user_field(query, operator, value, negate)

  # How the exchange ended (feature 038) and which way it travelled. All
  # four are atom columns with a vocabulary the resource pins with `one_of`,
  # so the picker offers a dropdown and the handler maps the string back
  # onto that vocabulary instead of interning it. "completed" is the spelling
  # of a NULL termination, the same word the monitor's filter uses.
  defp apply_field_condition(query, "termination", operator, value, negate),
    do:
      apply_atom_field(query, :termination, Termination.terminations(), operator, value, negate,
        nil_value: "completed"
      )

  defp apply_field_condition(query, "termination_phase", operator, value, negate),
    do: apply_atom_field(query, :termination_phase, Termination.phases(), operator, value, negate)

  defp apply_field_condition(query, "termination_reason", operator, value, negate),
    do:
      apply_atom_field(query, :termination_reason, Termination.reasons(), operator, value, negate)

  defp apply_field_condition(query, "direction", operator, value, negate),
    do: apply_atom_field(query, :direction, [:forward, :reverse], operator, value, negate)

  defp apply_field_condition(query, "test_executed", operator, value, negate),
    do: apply_boolean_field(query, :test_executed, operator, value, negate)

  defp apply_field_condition(query, "rules_applied", operator, value, negate),
    do: apply_boolean_field(query, :rules_applied, operator, value, negate)

  defp apply_field_condition(query, "test_result", operator, value, negate),
    do: apply_test_result_field(query, operator, value, negate)

  defp apply_field_condition(query, field, operator, _value, _negate) do
    Logger.warning("Unknown field/operator combination: #{field} #{operator}")
    query
  end

  # UUID field handler (id, exchange_id, proxy_user_id, reverse_site_id).
  #
  # The negative forms keep the rows whose column is NULL: `NULL != x` and
  # `NOT (NULL ILIKE p)` are NULL in SQL, not true, so without the guard
  # "reverse site id is not X" would drop every forward exchange, which has
  # no site at all. Same rule as the connection id and atom fields.
  defp apply_uuid_field(query, field, operator, value, negate) do
    pattern = "%#{escape_like_pattern(value)}%"

    case {operator, negated?(operator, negate)} do
      {op, false} when op in ["contains", "not_contains"] ->
        filter(query, fragment("CAST(? AS TEXT) ILIKE ?", ^Ash.Expr.ref(field), ^pattern))

      {op, true} when op in ["contains", "not_contains"] ->
        filter(
          query,
          is_nil(^Ash.Expr.ref(field)) or
            not fragment("CAST(? AS TEXT) ILIKE ?", ^Ash.Expr.ref(field), ^pattern)
        )

      {op, false} when op in ["eq", "not_eq"] ->
        filter(query, ^Ash.Expr.ref(field) == ^value)

      {op, true} when op in ["eq", "not_eq"] ->
        filter(query, is_nil(^Ash.Expr.ref(field)) or ^Ash.Expr.ref(field) != ^value)

      _ ->
        query
    end
  end

  # One field for both ends of the hop. An exchange carries an inbound and an
  # outbound connection id, and an id pasted out of the Connections tab belongs
  # to whichever side the user was looking at, so a condition on it matches
  # either — the same rule the simple form's Connection ID box follows.
  #
  # Either id can be NULL (a passthrough has no inbound row, a served-from-mock
  # exchange no outbound one), and SQL's three-valued logic would drop those
  # rows from a negated condition: `NOT (NULL = x)` is NULL, not true. The
  # negative form is therefore spelled out per side with its own null guard
  # rather than wrapping the positive one in NOT — "connection id is not X"
  # must keep the exchanges that have no connection id at all.
  defp apply_connection_id_field(query, operator, value, negate) do
    if negated?(operator, negate) do
      apply_connection_id_mismatch(query, operator, value)
    else
      apply_connection_id_match(query, operator, value)
    end
  end

  defp apply_connection_id_match(query, operator, value)
       when operator in ["contains", "not_contains"] do
    pattern = connection_id_pattern(value)

    filter(
      query,
      fragment("CAST(? AS TEXT) ILIKE ?", inbound_connection_id, ^pattern) or
        fragment("CAST(? AS TEXT) ILIKE ?", outbound_connection_id, ^pattern)
    )
  end

  defp apply_connection_id_match(query, operator, value) when operator in ["eq", "not_eq"] do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} ->
        filter(query, inbound_connection_id == ^uuid or outbound_connection_id == ^uuid)

      # Not an id at all: compare as text so the condition narrows to nothing.
      # Dropping it instead would silently widen the query to everything.
      :error ->
        filter(
          query,
          fragment("CAST(? AS TEXT) = ?", inbound_connection_id, ^value) or
            fragment("CAST(? AS TEXT) = ?", outbound_connection_id, ^value)
        )
    end
  end

  defp apply_connection_id_match(query, _operator, _value), do: query

  defp apply_connection_id_mismatch(query, operator, value)
       when operator in ["contains", "not_contains"] do
    pattern = connection_id_pattern(value)

    filter(
      query,
      (is_nil(inbound_connection_id) or
         not fragment("CAST(? AS TEXT) ILIKE ?", inbound_connection_id, ^pattern)) and
        (is_nil(outbound_connection_id) or
           not fragment("CAST(? AS TEXT) ILIKE ?", outbound_connection_id, ^pattern))
    )
  end

  defp apply_connection_id_mismatch(query, operator, value) when operator in ["eq", "not_eq"] do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} ->
        filter(
          query,
          (is_nil(inbound_connection_id) or inbound_connection_id != ^uuid) and
            (is_nil(outbound_connection_id) or outbound_connection_id != ^uuid)
        )

      :error ->
        query
    end
  end

  defp apply_connection_id_mismatch(query, _operator, _value), do: query

  defp connection_id_pattern(value), do: "%#{escape_like_pattern(value)}%"

  # The builder can negate twice: a `not_*` operator and the row's NOT toggle
  # cancel each other out.
  defp negated?(operator, negate), do: operator in ["not_contains", "not_eq"] != negate

  # String field handler (url, client_ip, alpn_protocol, auth_method, auth_ip).
  # The negative forms keep NULL rows, for the reason given on
  # `apply_uuid_field/5`: an exchange with no ALPN token is not "h2".
  defp apply_string_field(query, field, operator, value, negate) do
    pattern = "%#{escape_like_pattern(value)}%"

    case {operator, negated?(operator, negate)} do
      {op, false} when op in ["contains", "not_contains"] ->
        filter(query, ilike(^Ash.Expr.ref(field), ^pattern))

      {op, true} when op in ["contains", "not_contains"] ->
        filter(
          query,
          is_nil(^Ash.Expr.ref(field)) or not ilike(^Ash.Expr.ref(field), ^pattern)
        )

      {op, false} when op in ["eq", "not_eq"] ->
        filter(query, ^Ash.Expr.ref(field) == ^value)

      {op, true} when op in ["eq", "not_eq"] ->
        filter(query, is_nil(^Ash.Expr.ref(field)) or ^Ash.Expr.ref(field) != ^value)

      _ ->
        query
    end
  end

  # Enum field handler (method, client_protocol)
  defp apply_enum_field(query, field, operator, value, negate) do
    case {operator, negate} do
      {"eq", false} ->
        filter(query, ^Ash.Expr.ref(field) == ^value)

      {"eq", true} ->
        filter(query, ^Ash.Expr.ref(field) != ^value)

      {"not_eq", _} ->
        filter(query, ^Ash.Expr.ref(field) != ^value)

      {"in", false} ->
        values = parse_list_value(value)
        filter(query, ^Ash.Expr.ref(field) in ^values)

      {"in", true} ->
        values = parse_list_value(value)
        filter(query, ^Ash.Expr.ref(field) not in ^values)

      {"not_in", _} ->
        values = parse_list_value(value)
        filter(query, ^Ash.Expr.ref(field) not in ^values)

      _ ->
        query
    end
  end

  # Numeric field handler with equality and list operations (status_code)
  defp apply_numeric_field(query, field, operator, value, negate) do
    case {operator, negate} do
      {"eq", false} ->
        code = parse_integer(value)
        filter(query, ^Ash.Expr.ref(field) == ^code)

      {"eq", true} ->
        code = parse_integer(value)
        filter(query, ^Ash.Expr.ref(field) != ^code)

      {"not_eq", _} ->
        code = parse_integer(value)
        filter(query, ^Ash.Expr.ref(field) != ^code)

      {"in", false} ->
        codes = parse_list_value(value) |> Enum.map(&parse_integer/1)
        filter(query, ^Ash.Expr.ref(field) in ^codes)

      {"in", true} ->
        codes = parse_list_value(value) |> Enum.map(&parse_integer/1)
        filter(query, ^Ash.Expr.ref(field) not in ^codes)

      {"not_in", _} ->
        codes = parse_list_value(value) |> Enum.map(&parse_integer/1)
        filter(query, ^Ash.Expr.ref(field) not in ^codes)

      {op, _} when op in ["gt", "gte", "lt", "lte"] ->
        apply_numeric_comparison(query, field, op, value)

      _ ->
        query
    end
  end

  # Numeric comparison handler (response_time_us, request_body_size, response_body_size)
  defp apply_numeric_comparison(query, field, operator, value) do
    num = parse_integer(value)

    case operator do
      "eq" -> filter(query, ^Ash.Expr.ref(field) == ^num)
      "not_eq" -> filter(query, ^Ash.Expr.ref(field) != ^num)
      "gt" -> filter(query, ^Ash.Expr.ref(field) > ^num)
      "gte" -> filter(query, ^Ash.Expr.ref(field) >= ^num)
      "lt" -> filter(query, ^Ash.Expr.ref(field) < ^num)
      "lte" -> filter(query, ^Ash.Expr.ref(field) <= ^num)
      _ -> query
    end
  end

  # Body field handler (request_body, response_body)
  defp apply_body_field(query, field, operator, value, negate) do
    pattern = "%#{escape_like_pattern(value)}%"
    matches = MaskedSearch.ash_body_ilike(masked(query), Ash.Expr.ref(field), pattern)

    case {operator, negate} do
      {"contains", false} ->
        filter(query, ^matches)

      {"contains", true} ->
        filter(query, not (^matches))

      {"not_contains", _} ->
        filter(query, not (^matches))

      _ ->
        query
    end
  end

  # Boolean field handler (test_executed, rules_applied)
  defp apply_boolean_field(query, field, operator, value, negate) do
    bool_value = parse_boolean(value)
    effective_negate = if operator == "not_eq", do: true, else: negate

    case {bool_value, effective_negate} do
      {true, false} ->
        filter(query, ^Ash.Expr.ref(field) == true)

      {true, true} ->
        filter(query, is_nil(^Ash.Expr.ref(field)) or ^Ash.Expr.ref(field) == false)

      {false, false} ->
        filter(query, is_nil(^Ash.Expr.ref(field)) or ^Ash.Expr.ref(field) == false)

      {false, true} ->
        filter(query, ^Ash.Expr.ref(field) == true)
    end
  end

  # Atom-vocabulary field handler (termination, termination_phase,
  # termination_reason, direction).
  #
  # The value arrives as the string the picker showed; it is matched against
  # the column's vocabulary and never interned, so a saved search that names a
  # reason the vocabulary has since dropped is ignored with a warning rather
  # than raising. `nil_value` is the spelling of a NULL column ("completed"
  # for termination); phase and reason have no such word, a completed
  # exchange simply has none.
  #
  # Three of the four columns are NULL on a completed exchange, and SQL's
  # three-valued logic would drop those rows from a plain negation:
  # `NOT (NULL = 'x')` is NULL, not true. The negative forms therefore spell
  # out the null case — "reason is not upstream_timeout" keeps the exchanges
  # that have no reason at all — the same rule the connection id field follows.
  defp apply_atom_field(query, field, vocabulary, operator, value, negate, opts \\ []) do
    nil_value = Keyword.get(opts, :nil_value)

    listed = if operator in ["in", "not_in"], do: parse_list_value(value), else: [value]

    raw_values =
      listed
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    {nil_wanted?, atoms} = resolve_atom_values(field, vocabulary, nil_value, raw_values)

    cond do
      operator not in ["eq", "not_eq", "in", "not_in"] ->
        query

      not nil_wanted? and atoms == [] ->
        query

      # A `not_*` operator and the row's NOT toggle cancel each other out.
      operator in ["not_eq", "not_in"] != negate ->
        apply_atom_mismatch(query, field, nil_wanted?, atoms)

      true ->
        apply_atom_match(query, field, nil_wanted?, atoms)
    end
  end

  defp resolve_atom_values(field, vocabulary, nil_value, raw_values) do
    Enum.reduce(raw_values, {false, []}, fn raw, {nil_wanted?, atoms} ->
      cond do
        raw == nil_value ->
          {true, atoms}

        atom = Enum.find(vocabulary, &(Atom.to_string(&1) == raw)) ->
          {nil_wanted?, atoms ++ [atom]}

        true ->
          Logger.warning("[QueryBuilder] Ignoring unknown #{field} value: #{inspect(raw)}")
          {nil_wanted?, atoms}
      end
    end)
  end

  defp apply_atom_match(query, field, true, []),
    do: filter(query, is_nil(^Ash.Expr.ref(field)))

  defp apply_atom_match(query, field, true, atoms),
    do: filter(query, is_nil(^Ash.Expr.ref(field)) or ^Ash.Expr.ref(field) in ^atoms)

  defp apply_atom_match(query, field, false, atoms),
    do: filter(query, ^Ash.Expr.ref(field) in ^atoms)

  defp apply_atom_mismatch(query, field, true, []),
    do: filter(query, not is_nil(^Ash.Expr.ref(field)))

  defp apply_atom_mismatch(query, field, true, atoms),
    do: filter(query, not is_nil(^Ash.Expr.ref(field)) and ^Ash.Expr.ref(field) not in ^atoms)

  defp apply_atom_mismatch(query, field, false, atoms),
    do: filter(query, is_nil(^Ash.Expr.ref(field)) or ^Ash.Expr.ref(field) not in ^atoms)

  # Proxy user field handler (proxy_user_name, proxy_user)
  defp apply_proxy_user_field(query, operator, value, negate) do
    should_negate = negate or operator in ["not_contains", "not_eq"]
    apply_proxy_user_filter(query, operator, value, should_negate)
  end

  defp apply_proxy_user_filter(query, op, value, false) when op in ["contains", "not_contains"] do
    filter(
      query,
      proxy_user.display_name |> ilike(^"%#{value}%") or
        proxy_user.username |> ilike(^"%#{value}%")
    )
  end

  defp apply_proxy_user_filter(query, op, value, true) when op in ["contains", "not_contains"] do
    filter(
      query,
      not (proxy_user.display_name |> ilike(^"%#{value}%") or
             proxy_user.username |> ilike(^"%#{value}%"))
    )
  end

  defp apply_proxy_user_filter(query, op, value, false) when op in ["eq", "not_eq"] do
    filter(query, proxy_user.display_name == ^value or proxy_user.username == ^value)
  end

  defp apply_proxy_user_filter(query, op, value, true) when op in ["eq", "not_eq"] do
    filter(query, proxy_user.display_name != ^value and proxy_user.username != ^value)
  end

  defp apply_proxy_user_filter(query, _operator, _value, _negate), do: query

  # Test result field handler
  defp apply_test_result_field(query, "eq", value, negate) do
    case safe_to_existing_atom(value) do
      {:ok, result_atom} -> apply_test_result_eq(query, result_atom, negate)
      :error -> log_unknown_test_result(query, value)
    end
  end

  defp apply_test_result_field(query, "not_eq", value, negate) do
    case safe_to_existing_atom(value) do
      # Flip negate: not_eq with negate=false → != (negate=true for eq)
      # not_eq with negate=true → double-negation becomes == (negate=false for eq)
      {:ok, result_atom} -> apply_test_result_eq(query, result_atom, !negate)
      :error -> log_unknown_test_result(query, value)
    end
  end

  defp apply_test_result_field(query, op, value, negate) when op in ["in", "not_in"] do
    result_atoms =
      value
      |> parse_list_value()
      |> Enum.flat_map(fn v ->
        case safe_to_existing_atom(v) do
          {:ok, atom} -> [atom]
          :error -> []
        end
      end)

    apply_test_result_list(query, result_atoms, op == "not_in" or negate)
  end

  defp apply_test_result_field(query, _operator, _value, _negate), do: query

  # Filter through `test_executions` (keyed by `test_executions.http_exchange_id`)
  # rather than the exchange's own `test_execution_id`: mocks set the latter, but
  # spy executions are recorded after the exchange row and never back-fill it,
  # so filtering on `test_execution` silently excluded every spy result.
  defp apply_test_result_eq(query, result_atom, false) do
    filter(query, exists(test_executions, execution_result == ^result_atom))
  end

  defp apply_test_result_eq(query, result_atom, true) do
    filter(query, exists(test_executions, execution_result != ^result_atom))
  end

  defp apply_test_result_list(query, result_atoms, false) do
    filter(query, exists(test_executions, execution_result in ^result_atoms))
  end

  defp apply_test_result_list(query, result_atoms, true) do
    filter(query, exists(test_executions, execution_result not in ^result_atoms))
  end

  defp log_unknown_test_result(query, value) do
    Logger.warning("Unknown test result value: #{inspect(value)}")
    query
  end

  # Headers field handler - complex JSONB operations
  defp apply_headers_field(query, operator, value, negate, columns \\ @header_columns) do
    case operator do
      op when op in ["contains", "not_contains"] ->
        case scan_text(value) do
          :none ->
            query

          {:ok, needle} ->
            apply_headers_contains(query, columns, needle, op == "not_contains" or negate)
        end

      op when op in ["eq", "not_eq"] ->
        should_negate = op == "not_eq" or negate
        apply_headers_eq(query, columns, value, should_negate)

      _ ->
        query
    end
  end

  defp apply_headers_contains(query, columns, needle, should_negate) do
    matches = headers_ilike(query, columns, "%#{String.downcase(needle)}%")

    if should_negate do
      filter(query, not (^matches))
    else
      filter(query, ^matches)
    end
  end

  # Either column of a header-shaped pair ILIKE the pattern, matched against
  # its masked form (MaskedSearch). Trailers are header fields and are masked
  # by the same list.
  defp headers_ilike(query, {req, resp}, pattern) do
    cfg = masked(query)

    expr(
      ^MaskedSearch.ash_json_ilike(cfg, req, :headers, pattern) or
        ^MaskedSearch.ash_json_ilike(cfg, resp, :headers, pattern)
    )
  end

  # Headers equality - handles key/value combinations. A value compared
  # under a masked key never matches (the screen cannot confirm it); key
  # existence is not gated, because the screen shows a masked header's name.
  defp apply_headers_eq(query, columns, %{"key" => key, "value" => val}, negate)
       when is_binary(key) and key != "" and is_binary(val) and val != "" do
    key = String.downcase(key)

    if MaskedSearch.masked_key?(masked(query), :headers, key) do
      masked_value_condition(query, negate)
    else
      apply_headers_key_value_filter(query, columns, key, val, negate)
    end
  end

  defp apply_headers_eq(query, columns, %{"key" => key, "value" => _}, negate)
       when is_binary(key) and key != "" do
    apply_headers_key_exists_filter(query, columns, String.downcase(key), negate)
  end

  defp apply_headers_eq(query, columns, %{"key" => _, "value" => val}, negate)
       when is_binary(val) and val != "" do
    apply_headers_value_search(query, columns, val, negate)
  end

  defp apply_headers_eq(query, columns, val, negate) when is_binary(val) and val != "" do
    apply_headers_value_search(query, columns, val, negate)
  end

  defp apply_headers_eq(query, _columns, _value, _negate), do: query

  # `key = value` under a masked key: no row can be confirmed to hold the
  # value, so the positive form matches nothing and the negated form
  # everything — both what the screen, showing the mask token, would say.
  defp masked_value_condition(query, false), do: filter(query, fragment("FALSE"))
  defp masked_value_condition(query, true), do: query

  # Load-test correlation tags. These live in the REQUEST headers only — a
  # response never carries them — so unlike the generic `headers` field they
  # do not also scan `response_headers`.
  #
  # `keys` is a list because one tag may have been spelled more than one way
  # over time (see @load_test_tag_headers); a row matches when any key holds
  # any of the wanted values. Header names are compared case-insensitively
  # (RFC 9110 §5.1) against stored original-case keys, values exactly.
  defp apply_load_test_tag_field(query, keys, operator, value, negate) do
    case operator do
      op when op in ["eq", "not_eq"] ->
        tag_equality(query, keys, tag_values(value), op == "not_eq" or negate)

      op when op in ["in", "not_in"] ->
        tag_equality(query, keys, tag_list_values(value), op == "not_in" or negate)

      op when op in ["contains", "not_contains"] ->
        tag_contains(query, keys, tag_values(value), op == "not_contains" or negate)

      _ ->
        query
    end
  end

  # A condition whose value reduces to nothing is a no-op, not an empty
  # result: a blank box is not a request to match zero rows.
  defp tag_equality(query, _keys, [], _negate), do: query

  defp tag_equality(query, keys, values, negate),
    do: tag_value_filter(query, keys, values, negate)

  defp tag_contains(query, _keys, [], _negate), do: query

  defp tag_contains(query, keys, [pattern | _], negate),
    do: tag_contains_filter(query, keys, pattern, negate)

  # Accept every shape the advanced-search UI and saved queries produce: a
  # bare string, a multi-select list, and the {key, value} map the JSON field
  # editor emits when a saved query is edited into one of these fields.
  defp tag_values(value) when is_binary(value) do
    case String.trim(value) do
      "" -> []
      trimmed -> [trimmed]
    end
  end

  defp tag_values(value) when is_list(value), do: Enum.flat_map(value, &tag_values/1)

  defp tag_values(%{"value" => value}), do: tag_values(value)

  defp tag_values(value) when is_integer(value), do: [to_string(value)]

  defp tag_values(_value), do: []

  # `in`/`not_in` additionally accept a comma-separated string, the way
  # `parse_list_value/1` does for every other list-operator field. The
  # multi-select always sends a real list, so this is for the hand-built and
  # saved-search JSON that writes `"http,http2"` the way one would for
  # `method` or `client_protocol`; without it the whole string is looked up
  # as one literal header value and matches nothing.
  #
  # `eq` deliberately does NOT split. A value containing a comma is a value,
  # and quietly widening an equality into an OR answers a different question
  # than the one asked — which is also why `parse_list_value/1` is reached
  # only from the list operators in `apply_enum_field/5`.
  defp tag_list_values(value) when is_binary(value), do: parse_list_value(value)

  defp tag_list_values(value) when is_list(value), do: Enum.flat_map(value, &tag_list_values/1)

  defp tag_list_values(%{"value" => value}), do: tag_list_values(value)

  defp tag_list_values(value), do: tag_values(value)

  defp tag_value_filter(query, keys, values, true) do
    filter(
      query,
      not fragment(
        "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ANY(?) AND kv.v = ANY(?))",
        request_headers,
        ^keys,
        ^values
      )
    )
  end

  defp tag_value_filter(query, keys, values, false) do
    filter(
      query,
      fragment(
        "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ANY(?) AND kv.v = ANY(?))",
        request_headers,
        ^keys,
        ^values
      )
    )
  end

  defp tag_contains_filter(query, keys, pattern, negate) do
    like = "%#{escape_like_pattern(pattern)}%"

    if negate do
      filter(
        query,
        not fragment(
          "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ANY(?) AND kv.v ILIKE ?)",
          request_headers,
          ^keys,
          ^like
        )
      )
    else
      filter(
        query,
        fragment(
          "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ANY(?) AND kv.v ILIKE ?)",
          request_headers,
          ^keys,
          ^like
        )
      )
    end
  end

  # Header NAMES are case-insensitive (RFC 9110 §5.1). Stored header keys keep
  # their original casing, so key lookups match case-insensitively via
  # `lower(key)` (the search `key` is already lowercased by the caller). This
  # also matches legacy rows whose keys were stored lowercased. Header VALUES
  # remain matched exactly, preserving prior semantics.
  defp apply_headers_key_value_filter(query, {req, resp}, key, val, true) do
    filter(
      query,
      not (fragment(
             "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ? AND kv.v = ?)",
             ^req,
             ^key,
             ^val
           ) or
             fragment(
               "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ? AND kv.v = ?)",
               ^resp,
               ^key,
               ^val
             ))
    )
  end

  defp apply_headers_key_value_filter(query, {req, resp}, key, val, false) do
    filter(
      query,
      fragment(
        "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ? AND kv.v = ?)",
        ^req,
        ^key,
        ^val
      ) or
        fragment(
          "EXISTS (SELECT 1 FROM jsonb_each_text(COALESCE((?)::jsonb, '{}'::jsonb)) AS kv(k, v) WHERE lower(kv.k) = ? AND kv.v = ?)",
          ^resp,
          ^key,
          ^val
        )
    )
  end

  defp apply_headers_key_exists_filter(query, {req, resp}, key, true) do
    filter(
      query,
      not (fragment(
             "EXISTS (SELECT 1 FROM jsonb_object_keys(COALESCE((?)::jsonb, '{}'::jsonb)) AS k WHERE lower(k) = ?)",
             ^req,
             ^key
           ) or
             fragment(
               "EXISTS (SELECT 1 FROM jsonb_object_keys(COALESCE((?)::jsonb, '{}'::jsonb)) AS k WHERE lower(k) = ?)",
               ^resp,
               ^key
             ))
    )
  end

  defp apply_headers_key_exists_filter(query, {req, resp}, key, false) do
    filter(
      query,
      fragment(
        "EXISTS (SELECT 1 FROM jsonb_object_keys(COALESCE((?)::jsonb, '{}'::jsonb)) AS k WHERE lower(k) = ?)",
        ^req,
        ^key
      ) or
        fragment(
          "EXISTS (SELECT 1 FROM jsonb_object_keys(COALESCE((?)::jsonb, '{}'::jsonb)) AS k WHERE lower(k) = ?)",
          ^resp,
          ^key
        )
    )
  end

  defp apply_headers_value_search(query, columns, val, negate) do
    matches = headers_ilike(query, columns, "%#{val}%")

    if negate do
      filter(query, not (^matches))
    else
      filter(query, ^matches)
    end
  end

  # Query params field handler - similar to headers but single field
  defp apply_query_params_field(query, operator, value, negate) do
    case operator do
      op when op in ["contains", "not_contains"] ->
        case scan_text(value) do
          :none ->
            query

          {:ok, needle} ->
            apply_query_params_contains(query, needle, op == "not_contains" or negate)
        end

      op when op in ["eq", "not_eq"] ->
        should_negate = op == "not_eq" or negate
        apply_query_params_eq(query, value, should_negate)

      _ ->
        query
    end
  end

  defp apply_query_params_contains(query, needle, should_negate) do
    matches = params_ilike(query, "%#{String.downcase(needle)}%")

    if should_negate do
      filter(query, not (^matches))
    else
      filter(query, ^matches)
    end
  end

  # `query_params` ILIKE the pattern, matched against its masked form.
  defp params_ilike(query, pattern) do
    MaskedSearch.ash_json_ilike(
      masked(query),
      Ash.Expr.ref(:query_params),
      :query_params,
      pattern
    )
  end

  # The needle for a `contains` scan over headers or query params, or `:none`
  # when the value carries nothing to search for.
  #
  # `validate_condition/1` checks that a condition names a field and an
  # operator, never that the value suits them, and an advanced query is plain
  # URL or saved-search JSON — so a multi-select saved under `in` and later
  # switched to `contains` hands a LIST to a branch that expected a string.
  # `String.downcase/1` raised on it and `build_query/2`'s blanket rescue
  # turned that into a failed SEARCH, when every neighbouring handler ignores
  # a value it cannot use and leaves the rest of the query standing.
  #
  # A list takes its first element, as `tag_contains/4` does. Whitespace is
  # NOT trimmed: for a substring scan the spaces are part of the needle, and
  # `tag_values/1` trims only because an exact tag match cannot want them.
  # A map without a usable `"value"` is `:none` rather than the old `""`,
  # which built `%%` — harmless for `contains`, but `not_contains` then
  # excluded every row on the strength of a value nobody supplied.
  defp scan_text(value) when is_binary(value) do
    if value == "", do: :none, else: {:ok, value}
  end

  defp scan_text(%{"value" => value}), do: scan_text(value)

  defp scan_text([value | _]), do: scan_text(value)

  defp scan_text(value) when is_integer(value), do: {:ok, to_string(value)}

  defp scan_text(_value), do: :none

  # Query params equality - handles key/value combinations
  defp apply_query_params_eq(query, %{"key" => key, "value" => val}, negate)
       when is_binary(key) and key != "" and is_binary(val) and val != "" do
    if MaskedSearch.masked_key?(masked(query), :query_params, key) do
      masked_value_condition(query, negate)
    else
      apply_query_params_key_value_filter(query, key, val, negate)
    end
  end

  defp apply_query_params_eq(query, %{"key" => key, "value" => _}, negate)
       when is_binary(key) and key != "" do
    apply_query_params_key_exists_filter(query, key, negate)
  end

  defp apply_query_params_eq(query, %{"key" => _, "value" => val}, negate)
       when is_binary(val) and val != "" do
    apply_query_params_value_search(query, val, negate)
  end

  defp apply_query_params_eq(query, val, negate) when is_binary(val) and val != "" do
    apply_query_params_value_search(query, val, negate)
  end

  defp apply_query_params_eq(query, _value, _negate), do: query

  defp apply_query_params_key_value_filter(query, key, val, true) do
    filter(
      query,
      not fragment(
        "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
        query_params,
        ^key,
        ^val
      )
    )
  end

  defp apply_query_params_key_value_filter(query, key, val, false) do
    filter(
      query,
      fragment(
        "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
        query_params,
        ^key,
        ^val
      )
    )
  end

  defp apply_query_params_key_exists_filter(query, key, true) do
    filter(query, not fragment("jsonb_exists((?)::jsonb, ?)", query_params, ^key))
  end

  defp apply_query_params_key_exists_filter(query, key, false) do
    filter(query, fragment("jsonb_exists((?)::jsonb, ?)", query_params, ^key))
  end

  defp apply_query_params_value_search(query, val, true) do
    filter(query, not (^params_ilike(query, "%#{val}%")))
  end

  defp apply_query_params_value_search(query, val, false) do
    filter(query, ^params_ilike(query, "%#{val}%"))
  end

  # Helper to parse boolean values
  defp parse_boolean(true), do: true
  defp parse_boolean(false), do: false
  defp parse_boolean("true"), do: true
  defp parse_boolean("false"), do: false
  defp parse_boolean(1), do: true
  defp parse_boolean(0), do: false
  defp parse_boolean("1"), do: true
  defp parse_boolean("0"), do: false
  defp parse_boolean(_), do: false

  # Helper to parse list values
  defp safe_to_existing_atom(value) when is_binary(value) do
    {:ok, String.to_existing_atom(value)}
  rescue
    ArgumentError -> :error
  end

  defp parse_list_value(value) when is_list(value), do: value

  defp parse_list_value(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  # Helper to parse integer values
  defp parse_integer(value) when is_integer(value), do: value

  defp parse_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> raise ArgumentError, "expected integer, got: #{inspect(value)}"
    end
  end

  # The field is entered in milliseconds and stored in microseconds. A
  # fraction is meaningful at this scale and the "(ms)" label invites one, so
  # "1.5" is 1500 µs rather than the ArgumentError an integer-only parse
  # raised, which surfaced as "Failed to build query".
  defp milliseconds_to_us(value) when is_integer(value), do: value * 1000
  defp milliseconds_to_us(value) when is_float(value), do: round(value * 1000)

  defp milliseconds_to_us(value) when is_binary(value) do
    case Float.parse(value) do
      {ms, ""} -> round(ms * 1000)
      _ -> raise ArgumentError, "expected a number of milliseconds, got: #{inspect(value)}"
    end
  end

  # Validate a single condition
  defp validate_condition(condition) do
    errors = []

    errors =
      if condition["field"] == nil or condition["field"] == "" do
        ["Condition must have a field" | errors]
      else
        if valid_field?(condition["field"]) do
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

  # Check if a field is valid. `supported_fields/0` is what the picker offers;
  # this list is what a query may CONTAIN, so it keeps the retired
  # "exchange_id" alias that saved searches still carry.
  defp valid_field?(field) do
    field in [
      "id",
      "exchange_id",
      "url",
      "method",
      "status_code",
      "client_ip",
      "proxy_user_id",
      "connection_id",
      "proxy_user_name",
      "proxy_user",
      "headers",
      "query_params",
      "request_body",
      "response_body",
      "response_time_us",
      "request_body_size",
      "response_body_size",
      "client_protocol",
      "upstream_protocol",
      "test_executed",
      "test_result",
      "rules_applied",
      "termination",
      "termination_phase",
      "termination_reason",
      "direction",
      "trailers",
      "first_byte_response_time_us",
      "retry_count",
      "response_delivered_bytes",
      "response_advertised_bytes",
      "test_assertion_failed",
      "protocol_negotiated",
      "http2_multiplexed",
      "reverse_site_id",
      "alpn_protocol",
      "auth_method",
      "auth_ip"
    ] or is_map_key(@load_test_tag_headers, field)
  end

  @doc """
  Returns the list of supported fields with their configurations.
  """
  def supported_fields do
    %{
      "id" => %{
        type: :string,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Exchange ID"
      },
      "url" => %{
        type: :string,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "URL"
      },
      "method" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"],
        label: "Method"
      },
      "status_code" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte, :in, :not_in],
        label: "Status Code"
      },
      "client_ip" => %{
        type: :string,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Client IP"
      },
      "connection_id" => %{
        type: :string,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Connection ID"
      },
      "proxy_user_name" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Proxy User"
      },
      "headers" => %{
        type: :json,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Headers"
      },
      "query_params" => %{
        type: :json,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Query Parameters"
      },
      "request_body" => %{
        type: :text,
        operators: [:contains, :not_contains],
        label: "Request Body"
      },
      "response_body" => %{
        type: :text,
        operators: [:contains, :not_contains],
        label: "Response Body"
      },
      "response_time_us" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Response Time (ms)"
      },
      "request_body_size" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Request Body Size"
      },
      "response_body_size" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Response Body Size"
      },
      "client_protocol" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: ["HTTP/1.0", "HTTP/1.1", "HTTP/2"],
        label: "Client Protocol"
      },
      "upstream_protocol" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: ["HTTP/1.0", "HTTP/1.1", "HTTP/2"],
        label: "Upstream Protocol"
      },
      "test_executed" => %{
        type: :enum,
        operators: [:eq],
        values: ["true", "false"],
        label: "Test Executed"
      },
      "test_result" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: ["success", "failure", "error"],
        label: "Test Result"
      },
      "rules_applied" => %{
        type: :enum,
        operators: [:eq],
        values: ["true", "false"],
        label: "Rules Applied"
      },
      "termination" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: ["completed" | Enum.map(Termination.terminations(), &Atom.to_string/1)],
        value_labels: %{
          "completed" => "Completed",
          "client_aborted" => "Client aborted",
          "upstream_aborted" => "Upstream aborted",
          "proxy_refused" => "Proxy refused",
          "proxy_error" => "Proxy error"
        },
        label: "Outcome"
      },
      "termination_phase" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: Enum.map(Termination.phases(), &Atom.to_string/1),
        value_labels: %{
          "request_body" => "Request body",
          "awaiting_response_head" => "Awaiting response head",
          "response_body" => "Response body"
        },
        label: "Outcome Phase"
      },
      "termination_reason" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: Enum.map(Termination.reasons(), &Atom.to_string/1),
        label: "Outcome Reason"
      },
      "direction" => %{
        type: :enum,
        operators: [:eq, :not_eq],
        values: ["forward", "reverse"],
        value_labels: %{"forward" => "Forward", "reverse" => "Reverse"},
        label: "Direction"
      },
      "trailers" => %{
        type: :json,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Trailers"
      },
      "first_byte_response_time_us" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Time To First Byte (ms)"
      },
      "retry_count" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Retry Count"
      },
      "response_delivered_bytes" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Response Delivered Bytes"
      },
      "response_advertised_bytes" => %{
        type: :integer,
        operators: [:eq, :not_eq, :gt, :gte, :lt, :lte],
        label: "Response Advertised Bytes"
      },
      "test_assertion_failed" => %{
        type: :enum,
        operators: [:eq],
        values: ["true", "false"],
        label: "Test Assertion Failed"
      },
      "protocol_negotiated" => %{
        type: :enum,
        operators: [:eq],
        values: ["true", "false"],
        label: "Protocol Negotiated"
      },
      "http2_multiplexed" => %{
        type: :enum,
        operators: [:eq],
        values: ["true", "false"],
        label: "HTTP/2 Multiplexed"
      },
      "reverse_site_id" => %{
        type: :string,
        operators: [:contains, :not_contains, :eq, :not_eq],
        label: "Reverse Site ID"
      },
      "alpn_protocol" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "ALPN Protocol"
      },
      "auth_method" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Auth Method"
      },
      "auth_ip" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Auth IP"
      },
      "load_test_run_id" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Load Test Run ID"
      },
      "load_test_protocol" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: ReactiveProxy.Observatory.protocols(),
        label: "Load Test Protocol"
      },
      "load_test_size" => %{
        type: :enum,
        operators: [:eq, :not_eq, :in, :not_in],
        values: ReactiveProxy.Observatory.payload_sizes(),
        label: "Load Test Size"
      },
      "load_test_scenario" => %{
        type: :string,
        operators: [:eq, :not_eq, :contains, :not_contains],
        label: "Load Test Scenario"
      }
    }
  end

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
  match the masked forms `ReactiveProxy.Search.MaskedSearch` builds while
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
  @spec gate_masked_search(Ash.Query.t() | module(), Ash.UUID.t() | String.t() | nil) ::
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

  # The masking configuration stored on the query by `gate_masked_search/2`
  # (nil when the tenant's searches match stored values) or by
  # `search_stored_values/1` (nil). A query that went through neither is a
  # caller bug that would silently search raw values, so it raises.
  defp masked(%Ash.Query{context: %{masked_search: cfg}}), do: cfg

  defp masked(query) do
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
      apply_url_filter(query, "google|microsoft")
  """
  def apply_url_filter(query, nil), do: query
  def apply_url_filter(query, ""), do: query

  def apply_url_filter(query, url_filter) do
    apply_url_path_filter(query, parse_or_terms(url_filter), ref(:url))
  end

  @doc """
  Match pre-parsed OR terms against the path portion of a URL field.

  The query string is deliberately out of scope. Every surface renders URLs
  with it stripped (`display_url/1`, `strip_query_params/1`) because the raw
  query string is not masked, so a filter that read the hidden half reported
  hits the operator could not see in the row. Query-string values have their
  own filter, which reads the parsed `query_params` map.

  `field_ref` is an `Ash.Expr.ref/1,2` — `ref(:url)` for an exchange,
  `ref([:session], :upstream_url)` across a relationship.

  ## Examples

      apply_url_path_filter(query, ["complete/search"], ref(:url))
  """
  def apply_url_path_filter(query, [], _field_ref), do: query

  def apply_url_path_filter(query, [first | rest], field_ref) do
    condition =
      Enum.reduce(rest, url_path_ilike(field_ref, first), fn term, acc ->
        expr(^acc or ^url_path_ilike(field_ref, term))
      end)

    filter(query, ^condition)
  end

  # `split_part(url, '?', 1)` is the SQL half of `url_path/1`. The delimiter
  # rides as a bound parameter because a literal `?` in a fragment string is
  # read as a placeholder.
  defp url_path_ilike(field_ref, term) do
    pattern = "%#{escape_like_pattern(term)}%"
    expr(fragment("split_part(?, ?, 1) ILIKE ?", ^field_ref, ^"?", ^pattern))
  end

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
        url = MaskedSearch.ash_url(masked(query), Ash.Expr.ref(:url))

        filter(
          query,
          ^any_term(
            terms,
            fn p ->
              expr(
                fragment("? ILIKE ?", method, ^p) or fragment("? ILIKE ?", ^url, ^p) or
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

  # Either text body ILIKE the pattern, matched against its masked form.
  defp bodies_ilike(query, pattern) do
    cfg = masked(query)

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
  Filter by request ID (supports partial matching with OR).

  ## Examples

      apply_id_filter(query, "abc123")
      apply_id_filter(query, "abc|def")  # match either
  """
  def apply_id_filter(query, nil), do: query
  def apply_id_filter(query, ""), do: query

  def apply_id_filter(query, id_filter) do
    id_terms =
      id_filter
      |> String.split("|")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    case id_terms do
      [] ->
        query

      [first | rest] ->
        fp = "%#{escape_like_pattern(first)}%"
        initial = expr(fragment("CAST(? AS TEXT) ILIKE ?", id, ^fp))

        combined =
          Enum.reduce(rest, initial, fn term, acc ->
            p = "%#{escape_like_pattern(term)}%"
            expr(^acc or fragment("CAST(? AS TEXT) ILIKE ?", id, ^p))
          end)

        filter(query, ^combined)
    end
  end

  @doc """
  Filter by inbound connection ID (UUID).

  Silently ignores invalid UUIDs to prevent database errors.

  ## Examples

      apply_inbound_connection_id_filter(query, "550e8400-e29b-41d4-a716-446655440000")
  """
  def apply_inbound_connection_id_filter(query, nil), do: query
  def apply_inbound_connection_id_filter(query, ""), do: query

  def apply_inbound_connection_id_filter(query, id) do
    case Ecto.UUID.cast(id) do
      {:ok, _} -> filter(query, inbound_connection_id == ^id)
      :error -> query
    end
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
      {:ok, _} -> filter(query, inbound_connection_id == ^id or outbound_connection_id == ^id)
      :error -> query
    end
  end

  @doc """
  Filter by outbound connection ID (UUID).

  Silently ignores invalid UUIDs to prevent database errors.

  ## Examples

      apply_outbound_connection_id_filter(query, "550e8400-e29b-41d4-a716-446655440000")
  """
  def apply_outbound_connection_id_filter(query, nil), do: query
  def apply_outbound_connection_id_filter(query, ""), do: query

  def apply_outbound_connection_id_filter(query, id) do
    case Ecto.UUID.cast(id) do
      {:ok, _} -> filter(query, outbound_connection_id == ^id)
      :error -> query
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

  @doc """
  Parse OR-separated search terms.

  ## Examples

      parse_or_terms("foo|bar|baz")  # ["foo", "bar", "baz"]
      parse_or_terms("single")       # ["single"]
  """
  def parse_or_terms(nil), do: []
  def parse_or_terms(""), do: []

  def parse_or_terms(search_string) do
    search_string
    |> String.split("|")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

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

  @doc """
  Escape special SQL LIKE pattern characters to prevent SQL injection.

  Escapes `%`, `_`, and `\\` which have special meaning in SQL LIKE patterns.
  """
  def escape_like_pattern(value) when is_binary(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  def escape_like_pattern(value), do: value
end
