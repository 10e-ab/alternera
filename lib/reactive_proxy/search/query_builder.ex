defmodule ReactiveProxy.Search.QueryBuilder do
  @moduledoc """
  Builds Ash queries from advanced search query structures.

  NOTE: This is a simplified version that works with Ash's filter syntax.
  It handles basic conditions and simple grouping. For complex nested AND/OR logic,
  further refinement may be needed.
  """

  import Ash.Query
  require Logger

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

  # Field-specific condition handlers - dispatch based on field name
  defp apply_field_condition(query, "id", operator, value, negate),
    do: apply_uuid_field(query, :id, operator, value, negate)

  defp apply_field_condition(query, "exchange_id", operator, value, negate),
    do: apply_uuid_field(query, :id, operator, value, negate)

  defp apply_field_condition(query, "proxy_user_id", operator, value, negate),
    do: apply_uuid_field(query, :proxy_user_id, operator, value, negate)

  defp apply_field_condition(query, "url", operator, value, negate),
    do: apply_string_field(query, :url, operator, value, negate)

  defp apply_field_condition(query, "client_ip", operator, value, negate),
    do: apply_string_field(query, :client_ip, operator, value, negate)

  defp apply_field_condition(query, "method", operator, value, negate),
    do: apply_enum_field(query, :method, operator, value, negate)

  defp apply_field_condition(query, "client_protocol", operator, value, negate),
    do: apply_enum_field(query, :client_protocol, operator, value, negate)

  defp apply_field_condition(query, "status_code", operator, value, negate),
    do: apply_numeric_field(query, :status_code, operator, value, negate)

  defp apply_field_condition(query, "response_time_ms", operator, value, _negate),
    do: apply_numeric_comparison(query, :response_time_ms, operator, value)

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

  defp apply_field_condition(query, "query_params", operator, value, negate),
    do: apply_query_params_field(query, operator, value, negate)

  defp apply_field_condition(query, field, operator, value, negate)
       when field in ["proxy_user_name", "proxy_user"],
       do: apply_proxy_user_field(query, operator, value, negate)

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

  # UUID field handler (id, proxy_user_id, exchange_id)
  defp apply_uuid_field(query, field, operator, value, negate) do
    escaped_value = escape_like_pattern(value)

    case {operator, negate} do
      {"contains", false} ->
        filter(
          query,
          fragment("CAST(? AS TEXT) ILIKE ?", ^Ash.Expr.ref(field), ^"%#{escaped_value}%")
        )

      {"contains", true} ->
        filter(
          query,
          not fragment("CAST(? AS TEXT) ILIKE ?", ^Ash.Expr.ref(field), ^"%#{escaped_value}%")
        )

      {"not_contains", _} ->
        filter(
          query,
          not fragment("CAST(? AS TEXT) ILIKE ?", ^Ash.Expr.ref(field), ^"%#{escaped_value}%")
        )

      {"eq", false} ->
        filter(query, ^Ash.Expr.ref(field) == ^value)

      {"eq", true} ->
        filter(query, ^Ash.Expr.ref(field) != ^value)

      {"not_eq", _} ->
        filter(query, ^Ash.Expr.ref(field) != ^value)

      _ ->
        query
    end
  end

  # String field handler (url, client_ip)
  defp apply_string_field(query, field, operator, value, negate) do
    case {operator, negate} do
      {"contains", false} ->
        filter(query, ilike(^Ash.Expr.ref(field), ^"%#{value}%"))

      {"contains", true} ->
        filter(query, not ilike(^Ash.Expr.ref(field), ^"%#{value}%"))

      {"not_contains", _} ->
        filter(query, not ilike(^Ash.Expr.ref(field), ^"%#{value}%"))

      {"eq", false} ->
        filter(query, ^Ash.Expr.ref(field) == ^value)

      {"eq", true} ->
        filter(query, ^Ash.Expr.ref(field) != ^value)

      {"not_eq", _} ->
        filter(query, ^Ash.Expr.ref(field) != ^value)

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

  # Numeric comparison handler (response_time_ms, request_body_size, response_body_size)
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
    pattern = "%#{value}%"

    case {operator, negate} do
      {"contains", false} ->
        filter(query, ilike(^Ash.Expr.ref(field), ^pattern))

      {"contains", true} ->
        filter(query, not ilike(^Ash.Expr.ref(field), ^pattern))

      {"not_contains", _} ->
        filter(query, not ilike(^Ash.Expr.ref(field), ^pattern))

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
  defp apply_test_result_field(query, operator, value, negate) do
    case operator do
      "eq" ->
        result_atom = String.to_existing_atom(value)

        if negate do
          query
          |> Ash.Query.load(:test_execution)
          |> filter(test_execution.execution_result != ^result_atom)
        else
          query
          |> Ash.Query.load(:test_execution)
          |> filter(test_execution.execution_result == ^result_atom)
        end

      "not_eq" ->
        result_atom = String.to_existing_atom(value)

        query
        |> Ash.Query.load(:test_execution)
        |> filter(test_execution.execution_result != ^result_atom)

      op when op in ["in", "not_in"] ->
        results = parse_list_value(value)
        result_atoms = Enum.map(results, &String.to_existing_atom/1)
        should_negate = op == "not_in" or negate

        if should_negate do
          query
          |> Ash.Query.load(:test_execution)
          |> filter(test_execution.execution_result not in ^result_atoms)
        else
          query
          |> Ash.Query.load(:test_execution)
          |> filter(test_execution.execution_result in ^result_atoms)
        end

      _ ->
        query
    end
  end

  # Headers field handler - complex JSONB operations
  defp apply_headers_field(query, operator, value, negate) do
    case operator do
      op when op in ["contains", "not_contains"] ->
        string_value = if is_map(value), do: Map.get(value, "value", ""), else: value
        pattern = "%#{String.downcase(string_value)}%"
        should_negate = op == "not_contains" or negate

        if should_negate do
          filter(
            query,
            not fragment(
              "(CAST(? AS TEXT) ILIKE ? OR CAST(? AS TEXT) ILIKE ?)",
              request_headers,
              ^pattern,
              response_headers,
              ^pattern
            )
          )
        else
          filter(
            query,
            fragment(
              "(CAST(? AS TEXT) ILIKE ? OR CAST(? AS TEXT) ILIKE ?)",
              request_headers,
              ^pattern,
              response_headers,
              ^pattern
            )
          )
        end

      op when op in ["eq", "not_eq"] ->
        should_negate = op == "not_eq" or negate
        apply_headers_eq(query, value, should_negate)

      _ ->
        query
    end
  end

  # Headers equality - handles key/value combinations
  defp apply_headers_eq(query, %{"key" => key, "value" => val}, negate)
       when is_binary(key) and key != "" and is_binary(val) and val != "" do
    apply_headers_key_value_filter(query, String.downcase(key), val, negate)
  end

  defp apply_headers_eq(query, %{"key" => key, "value" => _}, negate)
       when is_binary(key) and key != "" do
    apply_headers_key_exists_filter(query, String.downcase(key), negate)
  end

  defp apply_headers_eq(query, %{"key" => _, "value" => val}, negate)
       when is_binary(val) and val != "" do
    apply_headers_value_search(query, val, negate)
  end

  defp apply_headers_eq(query, val, negate) when is_binary(val) and val != "" do
    apply_headers_value_search(query, val, negate)
  end

  defp apply_headers_eq(query, _value, _negate), do: query

  defp apply_headers_key_value_filter(query, key, val, true) do
    filter(
      query,
      not (fragment(
             "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
             request_headers,
             ^key,
             ^val
           ) or
             fragment(
               "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
               response_headers,
               ^key,
               ^val
             ))
    )
  end

  defp apply_headers_key_value_filter(query, key, val, false) do
    filter(
      query,
      fragment(
        "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
        request_headers,
        ^key,
        ^val
      ) or
        fragment(
          "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
          response_headers,
          ^key,
          ^val
        )
    )
  end

  defp apply_headers_key_exists_filter(query, key, true) do
    filter(
      query,
      not (fragment("jsonb_exists((?)::jsonb, ?)", request_headers, ^key) or
             fragment("jsonb_exists((?)::jsonb, ?)", response_headers, ^key))
    )
  end

  defp apply_headers_key_exists_filter(query, key, false) do
    filter(
      query,
      fragment("jsonb_exists((?)::jsonb, ?)", request_headers, ^key) or
        fragment("jsonb_exists((?)::jsonb, ?)", response_headers, ^key)
    )
  end

  defp apply_headers_value_search(query, val, negate) do
    pattern = "%#{val}%"

    if negate do
      filter(
        query,
        not fragment(
          "(CAST(? AS TEXT) ILIKE ? OR CAST(? AS TEXT) ILIKE ?)",
          request_headers,
          ^pattern,
          response_headers,
          ^pattern
        )
      )
    else
      filter(
        query,
        fragment(
          "(CAST(? AS TEXT) ILIKE ? OR CAST(? AS TEXT) ILIKE ?)",
          request_headers,
          ^pattern,
          response_headers,
          ^pattern
        )
      )
    end
  end

  # Query params field handler - similar to headers but single field
  defp apply_query_params_field(query, operator, value, negate) do
    case operator do
      op when op in ["contains", "not_contains"] ->
        string_value = if is_map(value), do: Map.get(value, "value", ""), else: value
        pattern = "%#{String.downcase(string_value)}%"
        should_negate = op == "not_contains" or negate

        if should_negate do
          filter(query, not fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))
        else
          filter(query, fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))
        end

      op when op in ["eq", "not_eq"] ->
        should_negate = op == "not_eq" or negate
        apply_query_params_eq(query, value, should_negate)

      _ ->
        query
    end
  end

  # Query params equality - handles key/value combinations
  defp apply_query_params_eq(query, %{"key" => key, "value" => val}, negate)
       when is_binary(key) and key != "" and is_binary(val) and val != "" do
    apply_query_params_key_value_filter(query, key, val, negate)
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
    pattern = "%#{val}%"
    filter(query, not fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))
  end

  defp apply_query_params_value_search(query, val, false) do
    pattern = "%#{val}%"
    filter(query, fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))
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
  defp parse_list_value(value) when is_list(value), do: value

  defp parse_list_value(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  # Helper to parse integer values
  defp parse_integer(value) when is_integer(value), do: value
  defp parse_integer(value) when is_binary(value), do: String.to_integer(value)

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

  # Check if a field is valid
  defp valid_field?(field) do
    field in [
      "id",
      "url",
      "method",
      "status_code",
      "client_ip",
      "proxy_user_id",
      "proxy_user_name",
      "proxy_user",
      "headers",
      "query_params",
      "request_body",
      "response_body",
      "response_time_ms",
      "request_body_size",
      "response_body_size",
      "client_protocol",
      "protocol_version",
      "test_executed",
      "test_result",
      "rules_applied"
    ]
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
      "response_time_ms" => %{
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
      "exchange_id" => %{
        type: :string,
        operators: [:eq, :not_eq],
        label: "Exchange ID"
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
  Filter by HTTP methods.

  ## Examples

      apply_method_filter(query, ["GET", "POST"])
      apply_method_filter(query, nil)  # no-op
  """
  def apply_method_filter(query, nil), do: query
  def apply_method_filter(query, []), do: query

  def apply_method_filter(query, methods) when is_list(methods) do
    filter(query, method in ^methods)
  end

  @doc """
  Filter by URL content (case-insensitive partial match).

  ## Examples

      apply_url_filter(query, "api.example.com")
      apply_url_filter(query, nil)  # no-op
  """
  def apply_url_filter(query, nil), do: query
  def apply_url_filter(query, ""), do: query

  def apply_url_filter(query, url_filter) do
    filter(query, ilike(url, ^"%#{url_filter}%"))
  end

  @doc """
  Filter by status code or range.

  Supports:
  - Exact codes: "200", "404"
  - Ranges: "2xx", "3xx", "4xx", "5xx"
  - Comma-separated: "200,404,500"

  Note: `"5xx"` matches all codes ≥ 500 with no upper bound, including non-standard
  CDN codes (e.g. 600–999). This is consistent with `TimelineStatusCodes`.

  ## Examples

      apply_status_filter(query, "200")
      apply_status_filter(query, "2xx")
      apply_status_filter(query, "200,404")
  """
  def apply_status_filter(query, nil), do: query
  def apply_status_filter(query, ""), do: query

  def apply_status_filter(query, "2xx"),
    do: filter(query, status_code >= 200 and status_code < 300)

  def apply_status_filter(query, "3xx"),
    do: filter(query, status_code >= 300 and status_code < 400)

  def apply_status_filter(query, "4xx"),
    do: filter(query, status_code >= 400 and status_code < 500)

  def apply_status_filter(query, "5xx"),
    # No upper bound — matches 5xx and non-standard codes ≥ 600 (e.g. CDN codes),
    # consistent with TimelineStatusCodes and search_live.ex apply_status_filter/2.
    do: filter(query, status_code >= 500)

  def apply_status_filter(query, status_filter) do
    status_codes = parse_status_codes(status_filter)
    apply_status_codes_filter(query, status_codes)
  end

  defp parse_status_codes(status_filter) do
    status_filter
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&parse_single_status_code/1)
    |> Enum.reject(&is_nil/1)
  end

  defp parse_single_status_code(s) do
    case Integer.parse(s) do
      {code, ""} -> code
      _ -> nil
    end
  end

  defp apply_status_codes_filter(query, []), do: query
  defp apply_status_codes_filter(query, [code]), do: filter(query, status_code == ^code)
  defp apply_status_codes_filter(query, codes), do: filter(query, status_code in ^codes)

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
    search_terms = parse_or_terms(search_str)

    Enum.reduce(search_terms, query, fn term, acc_query ->
      pattern = "%#{String.downcase(term)}%"

      filter(
        acc_query,
        fragment(
          "(CAST(? AS TEXT) ILIKE ? OR CAST(? AS TEXT) ILIKE ?)",
          request_headers,
          ^pattern,
          response_headers,
          ^pattern
        )
      )
    end)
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
    search_terms = parse_or_terms(search_str)

    Enum.reduce(search_terms, query, fn term, acc_query ->
      pattern = "%#{String.downcase(term)}%"
      filter(acc_query, fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))
    end)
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
    search_terms = parse_or_terms(search_str)

    Enum.reduce(search_terms, query, fn term, acc_query ->
      pattern = "%#{term}%"

      filter(
        acc_query,
        fragment(
          "(? ILIKE ? OR ? ILIKE ?)",
          request_text_body,
          ^pattern,
          response_text_body,
          ^pattern
        )
      )
    end)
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
    search_terms = parse_or_terms(search_str)

    if search_terms != [] do
      Enum.reduce(search_terms, query, fn term, acc_query ->
        pattern = "%#{term}%"

        filter(
          acc_query,
          fragment(
            "(? ILIKE ? OR ? ILIKE ? OR CAST(? AS TEXT) ILIKE ? OR CAST(? AS TEXT) ILIKE ? OR ? ILIKE ? OR ? ILIKE ?)",
            method,
            ^pattern,
            url,
            ^pattern,
            request_headers,
            ^pattern,
            response_headers,
            ^pattern,
            request_text_body,
            ^pattern,
            response_text_body,
            ^pattern
          )
        )
      end)
    else
      query
    end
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

    query =
      if min_ms do
        filter(query, response_time_ms >= ^min_ms)
      else
        query
      end

    if max_ms do
      filter(query, response_time_ms <= ^max_ms)
    else
      query
    end
  end

  @doc """
  Filter by body size for a specific field.

  ## Examples

      apply_body_size_filter(query, :request_body_size, ">100KB")
      apply_body_size_filter(query, :response_body_size, "<1MB")
  """
  def apply_body_size_filter(query, _field, nil), do: query
  def apply_body_size_filter(query, _field, ""), do: query

  def apply_body_size_filter(query, field, size_filter) do
    case parse_body_size(size_filter) do
      {:ok, operator, size} ->
        case {field, operator} do
          {:request_body_size, :gt} -> filter(query, request_body_size > ^size)
          {:request_body_size, :lt} -> filter(query, request_body_size < ^size)
          {:request_body_size, :eq} -> filter(query, request_body_size == ^size)
          {:response_body_size, :gt} -> filter(query, response_body_size > ^size)
          {:response_body_size, :lt} -> filter(query, response_body_size < ^size)
          {:response_body_size, :eq} -> filter(query, response_body_size == ^size)
          _ -> query
        end

      _ ->
        query
    end
  end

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
        filter(query, requested_at >= ^from_date)
      else
        query
      end

    if to_date do
      to_date = round_up_to_end_of_minute(to_date)
      filter(query, requested_at <= ^to_date)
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
        filter(query, protocol_version in ["HTTP/1.0", "HTTP/1.1"])

      "http2" ->
        filter(query, protocol_version == "HTTP/2")

      "none" ->
        filter(query, is_nil(protocol_version) or protocol_version == "")

      _ ->
        query
    end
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

    if Enum.empty?(id_terms) do
      query
    else
      Enum.reduce(id_terms, query, fn term, acc_query ->
        escaped_term = escape_like_pattern(term)
        filter(acc_query, fragment("CAST(? AS TEXT) ILIKE ?", id, ^"%#{escaped_term}%"))
      end)
    end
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
    case Regex.run(~r/^([<>]?)(\d+(?:\.\d+)?)\s*(B|KB|MB|GB)?$/i, String.trim(size_str)) do
      [_, op, num_str, unit] -> parse_body_size_components(op, num_str, unit)
      _ -> :error
    end
  end

  defp parse_body_size_components(op, num_str, unit) do
    case Float.parse(num_str) do
      {num, _} ->
        multiplier = Map.get(@size_multipliers, String.upcase(unit || "B"), 1)
        {:ok, parse_size_operator(op), round(num * multiplier)}

      _ ->
        :error
    end
  end

  defp parse_size_operator(">"), do: :gt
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
