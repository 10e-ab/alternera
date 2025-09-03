defmodule ReactiveProxy.Mcp.ProxyTools do
  @moduledoc """
  MCP tools for accessing HTTP log data with filtering capabilities.
  """

  use Ash.Resource, domain: ReactiveProxy.Mcp

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.DataMasker
  require Ash.Query

  actions do
    action :search_http_proxy_logs, :map do
      description """
      Search HTTP proxy traffic logs with advanced filtering.

      Supports filtering by:
      - Request ID (string - exact match)
      - Date range (ISO 8601 format strings for date_from and date_to)
      - HTTP methods (array of strings like ["GET", "POST"])
      - Status codes (string like "200", "2xx", "4xx")
      - URL content (string, supports | for OR: "google|microsoft")
      - Query parameters (string, supports | for OR)
      - Headers content (string, supports | for OR)
      - Body content (string, supports | for OR)
      - Response time ranges (integers in milliseconds)
      - Body size filters (strings like ">100KB", "<1MB")
      - All fields search (string, supports | for OR - uses full-text search)
      """

      argument :methods, {:array, :string} do
        description "Filter by HTTP methods (e.g., ['GET', 'POST'])"
        default []
      end

      argument :status, :string do
        description "Filter by status code or range (e.g., '200', '2xx', '4xx')"
      end

      argument :url_contains, :string do
        description "Filter by URL content (supports | for OR: 'google|microsoft')"
      end

      argument :query_params_contain, :string do
        description "Filter by query parameters (supports | for OR)"
      end

      argument :headers_contain, :string do
        description "Filter by headers content (supports | for OR)"
      end

      argument :body_contains, :string do
        description "Filter by body content (supports | for OR)"
      end

      argument :all, :string do
        description "Search across all fields (supports | for OR)"
      end

      argument :request_id, :string do
        description "Filter by specific request ID"
      end

      argument :date_from, :string do
        description "Filter requests from this date (ISO 8601 format)"
      end

      argument :date_to, :string do
        description "Filter requests until this date (ISO 8601 format)"
      end

      argument :response_time_min, :integer do
        description "Minimum response time in milliseconds"
      end

      argument :response_time_max, :integer do
        description "Maximum response time in milliseconds"
      end

      argument :request_body_size, :string do
        description "Filter request body size (e.g., '>100KB', '<1MB')"
      end

      argument :response_body_size, :string do
        description "Filter response body size (e.g., '>100KB', '<1MB')"
      end

      argument :limit, :integer do
        description "Maximum number of results to return"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        try do
          # Get the tenant from the context (authenticated via API key)
          tenant = Map.get(context, :actor)
          tenant_id = if tenant, do: tenant.id, else: nil

          # Build the query with filters
          query = build_filtered_query(input.arguments)

          # Execute the query with tenant context
          read_opts =
            if tenant_id do
              [actor: tenant, tenant: tenant_id, authorize?: false]
            else
              [actor: :system, authorize?: false]
            end

          case Ash.read(query, read_opts) do
            {:ok, logs} ->
              # Transform to response format
              results = format_results(logs, tenant_id)
              {:ok, %{logs: results, count: length(results)}}

            {:error, error} ->
              {:error, "Failed to fetch HTTP logs: #{inspect(error)}"}
          end
        rescue
          error ->
            {:error, "Error processing request: #{Exception.message(error)}"}
        end
      end
    end
  end

  # Build the Ash query with all filters applied using the same logic as SearchLive
  defp build_filtered_query(arguments) do
    import Ash.Query

    # Ensure limit is extracted properly
    limit = Map.get(arguments, :limit) || Map.get(arguments, "limit") || 100

    HttpExchange
    |> apply_request_id_filter(arguments[:request_id])
    |> apply_date_range_filter(arguments[:date_from], arguments[:date_to])
    |> sort(requested_at: :desc)
    |> limit(limit)
    |> apply_method_filter(arguments[:methods])
    |> apply_url_filter(arguments[:url_contains])
    |> apply_query_params_filter(arguments[:query_params_contain])
    |> apply_headers_filter(arguments[:headers_contain])
    |> apply_body_filter(arguments[:body_contains])
    |> apply_response_time_filter(arguments[:response_time_min], arguments[:response_time_max])
    |> apply_request_body_size_filter(arguments[:request_body_size])
    |> apply_response_body_size_filter(arguments[:response_body_size])
    |> apply_status_filter(arguments[:status])
    |> apply_all_filter(arguments[:all])
  end

  # Apply request ID filter
  defp apply_request_id_filter(query, nil), do: query
  defp apply_request_id_filter(query, ""), do: query

  defp apply_request_id_filter(query, request_id) do
    import Ash.Query
    filter(query, id == ^request_id)
  end

  # Apply date range filter
  defp apply_date_range_filter(query, nil, nil), do: query

  defp apply_date_range_filter(query, date_from, date_to) do
    import Ash.Query

    query =
      if date_from do
        case parse_datetime(date_from) do
          {:ok, from_dt} -> filter(query, requested_at >= ^from_dt)
          _ -> query
        end
      else
        query
      end

    if date_to do
      case parse_datetime(date_to) do
        {:ok, to_dt} -> filter(query, requested_at <= ^to_dt)
        _ -> query
      end
    else
      query
    end
  end

  # Parse ISO 8601 datetime string
  defp parse_datetime(nil), do: {:error, nil}
  defp parse_datetime(""), do: {:error, :empty}

  defp parse_datetime(datetime_str) do
    case DateTime.from_iso8601(datetime_str) do
      {:ok, dt, _offset} ->
        {:ok, dt}

      {:error, _} ->
        # Try parsing as naive and assume UTC
        case NaiveDateTime.from_iso8601(datetime_str) do
          {:ok, naive_dt} ->
            {:ok, DateTime.from_naive!(naive_dt, "Etc/UTC")}

          {:error, _} ->
            {:error, :invalid_format}
        end
    end
  end

  # Apply method filter
  defp apply_method_filter(query, nil), do: query
  defp apply_method_filter(query, []), do: query

  defp apply_method_filter(query, methods) when is_list(methods) do
    import Ash.Query
    filter(query, method in ^methods)
  end

  # Apply URL filter with OR support - using ilike for better performance
  defp apply_url_filter(query, nil), do: query
  defp apply_url_filter(query, ""), do: query

  defp apply_url_filter(query, url_filter) do
    import Ash.Query
    # Use ilike for case-insensitive partial matching like SearchLive
    filter(query, ilike(url, ^"%#{url_filter}%"))
  end

  # Apply query params filter using same approach as SearchLive
  defp apply_query_params_filter(query, nil), do: query
  defp apply_query_params_filter(query, ""), do: query

  defp apply_query_params_filter(query, params_filter) do
    search_terms = parse_or_terms(params_filter)
    import Ash.Query

    Enum.reduce(search_terms, query, fn term, acc_query ->
      pattern = "%#{String.downcase(term)}%"
      filter(acc_query, fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))
    end)
  end

  # Apply headers filter - search both request and response headers
  defp apply_headers_filter(query, nil), do: query
  defp apply_headers_filter(query, ""), do: query

  defp apply_headers_filter(query, headers_filter) do
    search_terms = parse_or_terms(headers_filter)
    import Ash.Query

    Enum.reduce(search_terms, query, fn term, acc_query ->
      pattern = "%#{String.downcase(term)}%"
      # Search in both request and response headers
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

  # Apply body filter - searches both request and response bodies like SearchLive
  defp apply_body_filter(query, nil), do: query
  defp apply_body_filter(query, ""), do: query

  defp apply_body_filter(query, body_filter) do
    search_terms = parse_or_terms(body_filter)
    import Ash.Query

    Enum.reduce(search_terms, query, fn term, acc_query ->
      pattern = "%#{term}%"
      # Search in both request and response bodies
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

  # Apply response time filters using exists like SearchLive
  defp apply_response_time_filter(query, nil, nil), do: query

  defp apply_response_time_filter(query, min, max) do
    import Ash.Query

    query =
      if min do
        filter(query, response_time_ms >= ^min)
      else
        query
      end

    if max do
      filter(query, response_time_ms <= ^max)
    else
      query
    end
  end

  # Apply request body size filter using same parsing as SearchLive
  defp apply_request_body_size_filter(query, nil), do: query
  defp apply_request_body_size_filter(query, ""), do: query

  defp apply_request_body_size_filter(query, size_filter) do
    case parse_body_size(size_filter) do
      {:ok, operator, size} ->
        import Ash.Query

        case operator do
          :gt -> filter(query, request_body_size > ^size)
          :lt -> filter(query, request_body_size < ^size)
          :eq -> filter(query, request_body_size == ^size)
          _ -> query
        end

      _ ->
        query
    end
  end

  # Apply response body size filter
  defp apply_response_body_size_filter(query, nil), do: query
  defp apply_response_body_size_filter(query, ""), do: query

  defp apply_response_body_size_filter(query, size_filter) do
    case parse_body_size(size_filter) do
      {:ok, operator, size} ->
        import Ash.Query

        case operator do
          :gt -> filter(query, response_body_size > ^size)
          :lt -> filter(query, response_body_size < ^size)
          :eq -> filter(query, response_body_size == ^size)
          _ -> query
        end

      _ ->
        query
    end
  end

  # Apply status filter
  defp apply_status_filter(query, nil), do: query
  defp apply_status_filter(query, ""), do: query

  defp apply_status_filter(query, status_filter) do
    import Ash.Query

    case Integer.parse(status_filter) do
      {code, ""} ->
        # Filter by exact status code
        filter(query, status_code == ^code)

      _ ->
        # Handle status ranges like "2xx", "4xx" etc.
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
            query
        end
    end
  end

  # Apply all filter - search across multiple fields
  defp apply_all_filter(query, nil), do: query
  defp apply_all_filter(query, ""), do: query

  defp apply_all_filter(query, search_str) do
    import Ash.Query

    # Since HttpExchange doesn't have search_vector, search across multiple fields
    search_terms = parse_or_terms(search_str)

    Enum.reduce(search_terms, query, fn term, acc_query ->
      pattern = "%#{term}%"
      # Search across url, headers, and bodies
      filter(
        acc_query,
        fragment(
          "(? ILIKE ? OR CAST(? AS TEXT) ILIKE ? OR CAST(? AS TEXT) ILIKE ? OR ? ILIKE ? OR ? ILIKE ?)",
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
  end

  # Parse OR terms from search string
  defp parse_or_terms(search_string) do
    search_string
    |> String.split("|")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  # Parse body size filter string matching SearchLive implementation
  defp parse_body_size(nil), do: :error
  defp parse_body_size(""), do: :error

  defp parse_body_size(size_str) do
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

  # Format results for MCP response
  defp format_results(exchanges, tenant_id \\ nil) do
    Enum.map(exchanges, fn exchange ->
      # Get masked data
      masked_headers = DataMasker.mask_headers(exchange.request_headers, tenant_id)
      masked_query_params = DataMasker.mask_query_params(exchange.query_params, tenant_id)

      # Build base request data
      result = %{
        id: exchange.id,
        timestamp: exchange.requested_at,
        method: exchange.method,
        url: exchange.url,
        headers: masked_headers,
        query_params: masked_query_params,
        client_ip: exchange.client_ip,
        user_agent: exchange.user_agent
      }

      # Add request body info if present
      result =
        if exchange.request_body_size && exchange.request_body_size > 0 do
          Map.merge(result, %{
            request_body: get_body_summary_for_exchange(exchange, :request),
            request_body_size: exchange.request_body_size,
            request_content_type: exchange.request_content_type
          })
        else
          result
        end

      # Add response if present (status_code indicates we have a response)
      if exchange.status_code do
        masked_response_headers = DataMasker.mask_headers(exchange.response_headers, tenant_id)

        response_data = %{
          status_code: exchange.status_code,
          response_headers: masked_response_headers,
          response_time_ms: exchange.response_time_ms,
          retry_count: exchange.retry_count || 0
        }

        # Add response body info if present
        response_data =
          if exchange.response_body_size && exchange.response_body_size > 0 do
            Map.merge(response_data, %{
              response_body: get_body_summary_for_exchange(exchange, :response),
              response_body_size: exchange.response_body_size,
              response_content_type: exchange.response_content_type
            })
          else
            response_data
          end

        Map.put(result, :response, response_data)
      else
        result
      end
    end)
  end

  # Get a summary of body content for exchanges
  defp get_body_summary_for_exchange(exchange, type) do
    {text_body, binary_body, body_size} =
      case type do
        :request ->
          {exchange.request_text_body, exchange.request_binary_body, exchange.request_body_size}

        :response ->
          {exchange.response_text_body, exchange.response_binary_body,
           exchange.response_body_size}
      end

    cond do
      text_body && text_body != "" ->
        # Return first 500 characters
        String.slice(text_body, 0, 500)

      binary_body ->
        "[Binary content - #{format_file_size(body_size)}]"

      true ->
        nil
    end
  end

  defp format_file_size(bytes) when is_integer(bytes) do
    cond do
      bytes >= 1_073_741_824 -> "#{Float.round(bytes / 1_073_741_824, 2)} GB"
      bytes >= 1_048_576 -> "#{Float.round(bytes / 1_048_576, 2)} MB"
      bytes >= 1024 -> "#{Float.round(bytes / 1024, 2)} KB"
      true -> "#{bytes} bytes"
    end
  end

  defp format_file_size(_), do: "0 bytes"
end
