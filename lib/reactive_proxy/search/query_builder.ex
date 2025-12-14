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
    try do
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

    # Apply based on combinator type
    result_query =
      case combinator do
        "and" ->
          # For AND, apply each condition sequentially (Ash chains them with AND)
          Enum.reduce(conditions, query, fn condition, acc_query ->
            apply_single_condition(acc_query, condition)
          end)

        "or" ->
          # For OR, we need to build each condition and combine using add_to_filter with :or
          case conditions do
            [] ->
              query

            [single] ->
              # Single condition, just apply it normally
              apply_single_condition(query, single)

            multiple ->
              # Multiple conditions - build each filter separately and combine with OR
              # Start with the first condition
              [first | rest] = multiple

              # Apply first condition to get initial query
              initial_query = apply_single_condition(query, first)

              # For remaining conditions, build filters and combine with OR
              Enum.reduce(rest, initial_query, fn condition, acc_query ->
                # Build a filter for this condition on a fresh query
                temp_query = apply_single_condition(Ash.Query.new(query.resource), condition)

                # Use add_to_filter with :or to combine
                case temp_query.filter do
                  nil ->
                    acc_query

                  false ->
                    acc_query

                  filter ->
                    # Get the current filter and add the new filter with OR
                    updated_filter =
                      case acc_query.filter do
                        nil ->
                          filter

                        false ->
                          filter

                        existing ->
                          # add_to_filter returns {:ok, filter} or {:error, error}
                          case Ash.Filter.add_to_filter(existing, filter, :or, %{}, %{}, %{}) do
                            {:ok, combined} ->
                              combined

                            {:error, error} ->
                              Logger.error(
                                "[QueryBuilder] Failed to combine filters with OR: #{inspect(error)}"
                              )

                              existing
                          end
                      end

                    %{acc_query | filter: updated_filter}
                end
              end)
          end

        _ ->
          Logger.warning("[QueryBuilder] Unknown combinator: #{combinator}, defaulting to AND")

          Enum.reduce(conditions, query, fn condition, acc_query ->
            apply_single_condition(acc_query, condition)
          end)
      end

    # Now apply nested groups (if any)
    result_query_with_groups =
      if groups != [] do
        Logger.debug("[QueryBuilder] Processing #{length(groups)} nested groups")

        Enum.reduce(groups, result_query, fn group, acc_query ->
          # Recursively apply the group using apply_conditions
          group_query = apply_conditions(Ash.Query.new(query.resource), group)

          # Get the filter from the group query
          case group_query.filter do
            nil ->
              acc_query

            false ->
              acc_query

            group_filter ->
              # Combine with current query using the parent combinator
              case acc_query.filter do
                nil ->
                  %{acc_query | filter: group_filter}

                false ->
                  %{acc_query | filter: group_filter}

                existing ->
                  # Use the combinator (and/or) to combine the group filter
                  combine_op =
                    case combinator do
                      "or" -> :or
                      _ -> :and
                    end

                  case Ash.Filter.add_to_filter(existing, group_filter, combine_op, %{}, %{}, %{}) do
                    {:ok, combined} ->
                      %{acc_query | filter: combined}

                    {:error, error} ->
                      Logger.error(
                        "[QueryBuilder] Failed to combine group filter: #{inspect(error)}"
                      )

                      acc_query
                  end
              end
          end
        end)
      else
        result_query
      end

    # Apply NOT to the entire result if needed
    if group_not do
      case result_query_with_groups.filter do
        nil ->
          Logger.warning("[QueryBuilder] Trying to negate empty filter, skipping NOT")
          result_query_with_groups

        false ->
          Logger.warning("[QueryBuilder] Trying to negate false filter, skipping NOT")
          result_query_with_groups

        filter_expr ->
          Logger.debug("[QueryBuilder] Applying NOT to filter")
          # Replace the filter with its negation instead of adding to it
          # Create a fresh query with the same resource and apply the NOT filter
          Ash.Query.new(query.resource)
          |> Ash.Query.filter(not (^filter_expr))
      end
    else
      result_query_with_groups
    end
  end

  # Apply a single condition to the query
  defp apply_single_condition(query, condition) do
    field = condition["field"]
    operator = condition["operator"]
    value = condition["value"]
    negate = condition["not"] || false

    Logger.debug(
      "[QueryBuilder] Applying condition: field=#{field}, operator=#{operator}, value=#{inspect(value)}, negate=#{negate}"
    )

    case {field, operator} do
      {"id", "contains"} ->
        # Use fragment to cast UUID to text for partial matching
        if negate do
          filter(query, not fragment("CAST(? AS TEXT) ILIKE ?", id, ^"%#{value}%"))
        else
          filter(query, fragment("CAST(? AS TEXT) ILIKE ?", id, ^"%#{value}%"))
        end

      {"id", "not_contains"} ->
        filter(query, not fragment("CAST(? AS TEXT) ILIKE ?", id, ^"%#{value}%"))

      {"id", "eq"} ->
        if negate do
          filter(query, id != ^value)
        else
          filter(query, id == ^value)
        end

      {"id", "not_eq"} ->
        filter(query, id != ^value)

      {"url", "contains"} ->
        if negate do
          filter(query, not ilike(url, ^"%#{value}%"))
        else
          filter(query, ilike(url, ^"%#{value}%"))
        end

      {"url", "not_contains"} ->
        filter(query, not ilike(url, ^"%#{value}%"))

      {"url", "eq"} ->
        if negate do
          filter(query, url != ^value)
        else
          filter(query, url == ^value)
        end

      {"url", "not_eq"} ->
        filter(query, url != ^value)

      {"method", "eq"} ->
        if negate do
          filter(query, method != ^value)
        else
          filter(query, method == ^value)
        end

      {"method", "not_eq"} ->
        filter(query, method != ^value)

      {"method", "in"} ->
        methods = parse_list_value(value)

        if negate do
          filter(query, method not in ^methods)
        else
          filter(query, method in ^methods)
        end

      {"method", "not_in"} ->
        methods = parse_list_value(value)
        filter(query, method not in ^methods)

      {"status_code", "eq"} ->
        code = parse_integer(value)

        if negate do
          filter(query, status_code != ^code)
        else
          filter(query, status_code == ^code)
        end

      {"status_code", "gte"} ->
        code = parse_integer(value)
        filter(query, status_code >= ^code)

      {"status_code", "gt"} ->
        code = parse_integer(value)
        filter(query, status_code > ^code)

      {"status_code", "lte"} ->
        code = parse_integer(value)
        filter(query, status_code <= ^code)

      {"status_code", "lt"} ->
        code = parse_integer(value)
        filter(query, status_code < ^code)

      {"status_code", "not_eq"} ->
        code = parse_integer(value)
        filter(query, status_code != ^code)

      {"status_code", "in"} ->
        codes = parse_list_value(value) |> Enum.map(&parse_integer/1)

        if negate do
          filter(query, status_code not in ^codes)
        else
          filter(query, status_code in ^codes)
        end

      {"status_code", "not_in"} ->
        codes = parse_list_value(value) |> Enum.map(&parse_integer/1)
        filter(query, status_code not in ^codes)

      {"proxy_user_id", "contains"} ->
        # Use fragment to cast UUID to text for partial matching
        if negate do
          filter(query, not fragment("CAST(? AS TEXT) ILIKE ?", proxy_user_id, ^"%#{value}%"))
        else
          filter(query, fragment("CAST(? AS TEXT) ILIKE ?", proxy_user_id, ^"%#{value}%"))
        end

      {"proxy_user_id", "not_contains"} ->
        filter(query, not fragment("CAST(? AS TEXT) ILIKE ?", proxy_user_id, ^"%#{value}%"))

      {"proxy_user_id", "eq"} ->
        if negate do
          filter(query, proxy_user_id != ^value)
        else
          filter(query, proxy_user_id == ^value)
        end

      {"proxy_user_id", "not_eq"} ->
        filter(query, proxy_user_id != ^value)

      {"proxy_user_name", "contains"} ->
        # Filter by proxy_user display_name or username
        if negate do
          filter(
            query,
            not (proxy_user.display_name |> ilike(^"%#{value}%") or
                   proxy_user.username |> ilike(^"%#{value}%"))
          )
        else
          filter(
            query,
            proxy_user.display_name |> ilike(^"%#{value}%") or
              proxy_user.username |> ilike(^"%#{value}%")
          )
        end

      {"proxy_user_name", "not_contains"} ->
        filter(
          query,
          not (proxy_user.display_name |> ilike(^"%#{value}%") or
                 proxy_user.username |> ilike(^"%#{value}%"))
        )

      {"proxy_user_name", "eq"} ->
        if negate do
          filter(query, proxy_user.display_name != ^value and proxy_user.username != ^value)
        else
          filter(query, proxy_user.display_name == ^value or proxy_user.username == ^value)
        end

      {"proxy_user_name", "not_eq"} ->
        filter(query, proxy_user.display_name != ^value and proxy_user.username != ^value)

      # Legacy "proxy_user" field - treat same as proxy_user_name
      {"proxy_user", "contains"} ->
        if negate do
          filter(
            query,
            not (proxy_user.display_name |> ilike(^"%#{value}%") or
                   proxy_user.username |> ilike(^"%#{value}%"))
          )
        else
          filter(
            query,
            proxy_user.display_name |> ilike(^"%#{value}%") or
              proxy_user.username |> ilike(^"%#{value}%")
          )
        end

      {"proxy_user", "not_contains"} ->
        filter(
          query,
          not (proxy_user.display_name |> ilike(^"%#{value}%") or
                 proxy_user.username |> ilike(^"%#{value}%"))
        )

      {"proxy_user", "eq"} ->
        if negate do
          filter(query, proxy_user.display_name != ^value and proxy_user.username != ^value)
        else
          filter(query, proxy_user.display_name == ^value or proxy_user.username == ^value)
        end

      {"proxy_user", "not_eq"} ->
        filter(query, proxy_user.display_name != ^value and proxy_user.username != ^value)

      {"client_ip", "contains"} ->
        if negate do
          filter(query, not ilike(client_ip, ^"%#{value}%"))
        else
          filter(query, ilike(client_ip, ^"%#{value}%"))
        end

      {"client_ip", "eq"} ->
        if negate do
          filter(query, client_ip != ^value)
        else
          filter(query, client_ip == ^value)
        end

      {"client_ip", "not_eq"} ->
        filter(query, client_ip != ^value)

      {"client_ip", "not_contains"} ->
        filter(query, not ilike(client_ip, ^"%#{value}%"))

      {"headers", "contains"} ->
        # Extract string value if it's a map (from switching from eq to contains)
        string_value = if is_map(value), do: Map.get(value, "value", ""), else: value
        pattern = "%#{String.downcase(string_value)}%"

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

      {"headers", "not_contains"} ->
        # Extract string value if it's a map (from switching from eq to not_contains)
        string_value = if is_map(value), do: Map.get(value, "value", ""), else: value
        pattern = "%#{String.downcase(string_value)}%"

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

      {"headers", "eq"} ->
        case value do
          %{"key" => key, "value" => val}
          when is_binary(key) and key != "" and is_binary(val) and val != "" ->
            # Both key and value provided - exact match
            # Note: Header keys are stored lowercase in HTTP
            key_lower = String.downcase(key)

            if negate do
              filter(
                query,
                not (fragment(
                       "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
                       request_headers,
                       ^key_lower,
                       ^val
                     ) or
                       fragment(
                         "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
                         response_headers,
                         ^key_lower,
                         ^val
                       ))
              )
            else
              filter(
                query,
                fragment(
                  "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
                  request_headers,
                  ^key_lower,
                  ^val
                ) or
                  fragment(
                    "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
                    response_headers,
                    ^key_lower,
                    ^val
                  )
              )
            end

          %{"key" => key, "value" => _} when is_binary(key) and key != "" ->
            # Only key provided - check if key exists
            key_lower = String.downcase(key)

            if negate do
              filter(
                query,
                not (fragment("jsonb_exists((?)::jsonb, ?)", request_headers, ^key_lower) or
                       fragment("jsonb_exists((?)::jsonb, ?)", response_headers, ^key_lower))
              )
            else
              filter(
                query,
                fragment("jsonb_exists((?)::jsonb, ?)", request_headers, ^key_lower) or
                  fragment("jsonb_exists((?)::jsonb, ?)", response_headers, ^key_lower)
              )
            end

          %{"key" => _, "value" => val} when is_binary(val) and val != "" ->
            # Only value provided - search in all header values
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

          # Fallback for backwards compatibility with string values (treat as value-only)
          val when is_binary(val) and val != "" ->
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

          # Empty or invalid value - skip condition
          _ ->
            query
        end

      {"headers", "not_eq"} ->
        # Reuse eq logic with negation
        case value do
          %{"key" => key, "value" => val}
          when is_binary(key) and key != "" and is_binary(val) and val != "" ->
            key_lower = String.downcase(key)

            filter(
              query,
              not (fragment(
                     "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
                     request_headers,
                     ^key_lower,
                     ^val
                   ) or
                     fragment(
                       "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
                       response_headers,
                       ^key_lower,
                       ^val
                     ))
            )

          %{"key" => key, "value" => _} when is_binary(key) and key != "" ->
            key_lower = String.downcase(key)

            filter(
              query,
              not (fragment("jsonb_exists((?)::jsonb, ?)", request_headers, ^key_lower) or
                     fragment("jsonb_exists((?)::jsonb, ?)", response_headers, ^key_lower))
            )

          %{"key" => _, "value" => val} when is_binary(val) and val != "" ->
            pattern = "%#{val}%"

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

          val when is_binary(val) and val != "" ->
            pattern = "%#{val}%"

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

          _ ->
            query
        end

      {"query_params", "contains"} ->
        # Extract string value if it's a map (from switching from eq to contains)
        string_value = if is_map(value), do: Map.get(value, "value", ""), else: value
        pattern = "%#{String.downcase(string_value)}%"

        if negate do
          filter(query, not fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))
        else
          filter(query, fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))
        end

      {"query_params", "not_contains"} ->
        # Extract string value if it's a map (from switching from eq to not_contains)
        string_value = if is_map(value), do: Map.get(value, "value", ""), else: value
        pattern = "%#{String.downcase(string_value)}%"
        filter(query, not fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))

      {"query_params", "eq"} ->
        case value do
          %{"key" => key, "value" => val}
          when is_binary(key) and key != "" and is_binary(val) and val != "" ->
            # Both key and value - exact match using JSONB contains operator
            if negate do
              filter(
                query,
                not fragment(
                  "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
                  query_params,
                  ^key,
                  ^val
                )
              )
            else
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

          %{"key" => key, "value" => _} when is_binary(key) and key != "" ->
            # Only key - check if key exists
            if negate do
              filter(query, not fragment("jsonb_exists((?)::jsonb, ?)", query_params, ^key))
            else
              filter(query, fragment("jsonb_exists((?)::jsonb, ?)", query_params, ^key))
            end

          %{"key" => _, "value" => val} when is_binary(val) and val != "" ->
            # Only value - search in all values
            pattern = "%#{val}%"

            if negate do
              filter(query, not fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))
            else
              filter(query, fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))
            end

          # Fallback for backwards compatibility
          val when is_binary(val) and val != "" ->
            pattern = "%#{val}%"

            if negate do
              filter(query, not fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))
            else
              filter(query, fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))
            end

          _ ->
            query
        end

      {"query_params", "not_eq"} ->
        case value do
          %{"key" => key, "value" => val}
          when is_binary(key) and key != "" and is_binary(val) and val != "" ->
            filter(
              query,
              not fragment(
                "(?)::jsonb @> jsonb_build_object(CAST(? AS text), CAST(? AS text))",
                query_params,
                ^key,
                ^val
              )
            )

          %{"key" => key, "value" => _} when is_binary(key) and key != "" ->
            filter(query, not fragment("jsonb_exists((?)::jsonb, ?)", query_params, ^key))

          %{"key" => _, "value" => val} when is_binary(val) and val != "" ->
            pattern = "%#{val}%"
            filter(query, not fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))

          val when is_binary(val) and val != "" ->
            pattern = "%#{val}%"
            filter(query, not fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))

          _ ->
            query
        end

      {"request_body", "contains"} ->
        pattern = "%#{value}%"

        if negate do
          filter(query, not ilike(request_text_body, ^pattern))
        else
          filter(query, ilike(request_text_body, ^pattern))
        end

      {"request_body", "not_contains"} ->
        pattern = "%#{value}%"
        filter(query, not ilike(request_text_body, ^pattern))

      {"response_body", "contains"} ->
        pattern = "%#{value}%"

        if negate do
          filter(query, not ilike(response_text_body, ^pattern))
        else
          filter(query, ilike(response_text_body, ^pattern))
        end

      {"response_body", "not_contains"} ->
        pattern = "%#{value}%"
        filter(query, not ilike(response_text_body, ^pattern))

      {"response_time_ms", op} when op in ["eq", "not_eq", "gt", "gte", "lt", "lte"] ->
        ms = parse_integer(value)

        case op do
          "eq" -> filter(query, response_time_ms == ^ms)
          "not_eq" -> filter(query, response_time_ms != ^ms)
          "gt" -> filter(query, response_time_ms > ^ms)
          "gte" -> filter(query, response_time_ms >= ^ms)
          "lt" -> filter(query, response_time_ms < ^ms)
          "lte" -> filter(query, response_time_ms <= ^ms)
        end

      {"request_body_size", op} when op in ["eq", "not_eq", "gt", "gte", "lt", "lte"] ->
        size = parse_integer(value)

        case op do
          "eq" -> filter(query, request_body_size == ^size)
          "not_eq" -> filter(query, request_body_size != ^size)
          "gt" -> filter(query, request_body_size > ^size)
          "gte" -> filter(query, request_body_size >= ^size)
          "lt" -> filter(query, request_body_size < ^size)
          "lte" -> filter(query, request_body_size <= ^size)
        end

      {"response_body_size", op} when op in ["eq", "not_eq", "gt", "gte", "lt", "lte"] ->
        size = parse_integer(value)

        case op do
          "eq" -> filter(query, response_body_size == ^size)
          "not_eq" -> filter(query, response_body_size != ^size)
          "gt" -> filter(query, response_body_size > ^size)
          "gte" -> filter(query, response_body_size >= ^size)
          "lt" -> filter(query, response_body_size < ^size)
          "lte" -> filter(query, response_body_size <= ^size)
        end

      {"client_protocol", "eq"} ->
        if negate do
          filter(query, client_protocol != ^value)
        else
          filter(query, client_protocol == ^value)
        end

      {"client_protocol", "in"} ->
        protocols = parse_list_value(value)

        if negate do
          filter(query, client_protocol not in ^protocols)
        else
          filter(query, client_protocol in ^protocols)
        end

      {"exchange_id", "eq"} ->
        if negate do
          filter(query, id != ^value)
        else
          filter(query, id == ^value)
        end

      {"exchange_id", "not_eq"} ->
        filter(query, id != ^value)

      {"test_executed", "eq"} ->
        bool_value = parse_boolean(value)

        if negate do
          if bool_value do
            # NOT true = false or NULL
            filter(query, is_nil(test_executed) or test_executed == false)
          else
            # NOT false = true
            filter(query, test_executed == true)
          end
        else
          if bool_value do
            # true = exactly true
            filter(query, test_executed == true)
          else
            # false = false or NULL (treat NULL as false)
            filter(query, is_nil(test_executed) or test_executed == false)
          end
        end

      {"test_executed", "not_eq"} ->
        bool_value = parse_boolean(value)

        if bool_value do
          # NOT true = false or NULL
          filter(query, is_nil(test_executed) or test_executed == false)
        else
          # NOT false = true
          filter(query, test_executed == true)
        end

      {"test_result", "eq"} ->
        # Convert value to atom (execution_result is stored as atom in DB)
        result_atom = String.to_existing_atom(value)

        if negate do
          # Load test_execution relationship and filter where execution_result != value
          query
          |> Ash.Query.load(:test_execution)
          |> filter(test_execution.execution_result != ^result_atom)
        else
          # Load test_execution relationship and filter where execution_result == value
          query
          |> Ash.Query.load(:test_execution)
          |> filter(test_execution.execution_result == ^result_atom)
        end

      {"test_result", "not_eq"} ->
        # Convert value to atom
        result_atom = String.to_existing_atom(value)

        query
        |> Ash.Query.load(:test_execution)
        |> filter(test_execution.execution_result != ^result_atom)

      {"test_result", "in"} ->
        # Parse list and convert to atoms
        results = parse_list_value(value)
        result_atoms = Enum.map(results, &String.to_existing_atom/1)

        if negate do
          query
          |> Ash.Query.load(:test_execution)
          |> filter(test_execution.execution_result not in ^result_atoms)
        else
          query
          |> Ash.Query.load(:test_execution)
          |> filter(test_execution.execution_result in ^result_atoms)
        end

      {"test_result", "not_in"} ->
        # Parse list and convert to atoms
        results = parse_list_value(value)
        result_atoms = Enum.map(results, &String.to_existing_atom/1)

        query
        |> Ash.Query.load(:test_execution)
        |> filter(test_execution.execution_result not in ^result_atoms)

      {"rules_applied", "eq"} ->
        bool_value = parse_boolean(value)

        if negate do
          if bool_value do
            # NOT true = false or NULL
            filter(query, is_nil(rules_applied) or rules_applied == false)
          else
            # NOT false = true
            filter(query, rules_applied == true)
          end
        else
          if bool_value do
            # true = exactly true
            filter(query, rules_applied == true)
          else
            # false = false or NULL (treat NULL as false)
            filter(query, is_nil(rules_applied) or rules_applied == false)
          end
        end

      {"rules_applied", "not_eq"} ->
        bool_value = parse_boolean(value)

        if bool_value do
          # NOT true = false or NULL
          filter(query, is_nil(rules_applied) or rules_applied == false)
        else
          # NOT false = true
          filter(query, rules_applied == true)
        end

      _ ->
        Logger.warning("Unknown field/operator combination: #{field} #{operator}")
        query
    end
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

  @doc """
  Returns a human-readable label for an operator.
  """
  def operator_label(operator) do
    case operator do
      "eq" -> "equals"
      "not_eq" -> "not equals"
      "contains" -> "contains"
      "not_contains" -> "does not contain"
      "gt" -> "greater than"
      "gte" -> "greater than or equal"
      "lt" -> "less than"
      "lte" -> "less than or equal"
      "in" -> "in"
      "not_in" -> "not in"
      _ -> operator
    end
  end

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
  - Ranges: "2xx", "4xx", "5xx"
  - Comma-separated: "200,404,500"

  ## Examples

      apply_status_filter(query, "200")
      apply_status_filter(query, "2xx")
      apply_status_filter(query, "200,404")
  """
  def apply_status_filter(query, nil), do: query
  def apply_status_filter(query, ""), do: query

  def apply_status_filter(query, status_filter) do
    case status_filter do
      "2xx" ->
        filter(query, status_code >= 200 and status_code < 300)

      "3xx" ->
        filter(query, status_code >= 300 and status_code < 400)

      "4xx" ->
        filter(query, status_code >= 400 and status_code < 500)

      "5xx" ->
        filter(query, status_code >= 500 and status_code < 600)

      _ ->
        # Try comma-separated exact codes
        status_codes =
          status_filter
          |> String.split(",")
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.map(fn s ->
            case Integer.parse(s) do
              {code, ""} -> code
              _ -> nil
            end
          end)
          |> Enum.reject(&is_nil/1)

        if Enum.empty?(status_codes) do
          query
        else
          if length(status_codes) == 1 do
            [code] = status_codes
            filter(query, status_code == ^code)
          else
            filter(query, status_code in ^status_codes)
          end
        end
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
        filter(acc_query, fragment("CAST(? AS TEXT) ILIKE ?", id, ^"%#{term}%"))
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
  def parse_body_size(nil), do: :error
  def parse_body_size(""), do: :error

  def parse_body_size(size_str) do
    case Regex.run(~r/^([<>]?)(\d+(?:\.\d+)?)\s*(B|KB|MB|GB)?$/i, String.trim(size_str)) do
      [_, op, num_str, unit] ->
        case Float.parse(num_str) do
          {num, _} ->
            multiplier =
              case String.upcase(unit || "B") do
                "B" -> 1
                "KB" -> 1024
                "MB" -> 1024 * 1024
                "GB" -> 1024 * 1024 * 1024
                _ -> 1
              end

            size_bytes = round(num * multiplier)

            operator =
              case op do
                ">" -> :gt
                "<" -> :lt
                _ -> :eq
              end

            {:ok, operator, size_bytes}

          _ ->
            :error
        end

      _ ->
        :error
    end
  end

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
end
