defmodule AliveProxy.Mcp.ProxyTools do
  @moduledoc """
  MCP tools for accessing proxy request/response data with filtering capabilities.
  """

  use Ash.Resource, domain: AliveProxy.Mcp

  alias AliveProxy.Proxy.ProxyRequest
  alias AliveProxy.DataMasker
  require Ash.Query

  actions do
    action :get_proxy_requests, :map do
      description """
      Get recent proxy requests and responses with advanced filtering.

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

      run fn input, _context ->
        try do
          # Build the query with filters
          query = build_filtered_query(input.arguments)

          # Execute the query
          case Ash.read(query, actor: :system, authorize?: false) do
            {:ok, requests} ->
              # Transform to response format
              results = format_results(requests)
              {:ok, %{requests: results, count: length(results)}}

            {:error, error} ->
              {:error, "Failed to fetch proxy requests: #{inspect(error)}"}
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

    ProxyRequest
    |> apply_request_id_filter(arguments[:request_id])
    |> apply_date_range_filter(arguments[:date_from], arguments[:date_to])
    |> sort(requested_at: :desc)
    |> limit(limit)
    |> load(:response)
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
  defp parse_datetime(nil), do: {:error, :nil}
  defp parse_datetime(""), do: {:error, :empty}
  
  defp parse_datetime(datetime_str) do
    case DateTime.from_iso8601(datetime_str) do
      {:ok, dt, _offset} -> {:ok, dt}
      {:error, _} ->
        # Try parsing as naive and assume UTC
        case NaiveDateTime.from_iso8601(datetime_str) do
          {:ok, naive_dt} -> 
            {:ok, DateTime.from_naive!(naive_dt, "Etc/UTC")}
          {:error, _} -> {:error, :invalid_format}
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

  # Apply headers filter - search both request and response headers like SearchLive
  defp apply_headers_filter(query, nil), do: query
  defp apply_headers_filter(query, ""), do: query

  defp apply_headers_filter(query, headers_filter) do
    search_terms = parse_or_terms(headers_filter)
    import Ash.Query

    Enum.reduce(search_terms, query, fn term, acc_query ->
      pattern = "%#{String.downcase(term)}%"
      # Search in both request and response headers like SearchLive
      filter(
        acc_query,
        fragment(
          "(CAST(? AS TEXT) ILIKE ? OR EXISTS (SELECT 1 FROM proxy_responses pr WHERE pr.request_id = ? AND CAST(pr.headers AS TEXT) ILIKE ?))",
          headers,
          ^pattern,
          id,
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
          "(? ILIKE ? OR EXISTS (SELECT 1 FROM proxy_responses pr WHERE pr.request_id = ? AND pr.text_body ILIKE ?))",
          text_body,
          ^pattern,
          id,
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
        filter(query, exists(response, response_time_ms >= ^min))
      else
        query
      end
      
    if max do
      filter(query, exists(response, response_time_ms <= ^max))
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
          :gt -> filter(query, body_size > ^size)
          :lt -> filter(query, body_size < ^size)
          :eq -> filter(query, body_size == ^size)
          _ -> query
        end
      _ ->
        query
    end
  end

  # Apply response body size filter using exists like SearchLive
  defp apply_response_body_size_filter(query, nil), do: query
  defp apply_response_body_size_filter(query, ""), do: query

  defp apply_response_body_size_filter(query, size_filter) do
    case parse_body_size(size_filter) do
      {:ok, operator, size} ->
        import Ash.Query
        case operator do
          :gt -> filter(query, exists(response, body_size > ^size))
          :lt -> filter(query, exists(response, body_size < ^size))
          :eq -> filter(query, exists(response, body_size == ^size))
          _ -> query
        end
      _ ->
        query
    end
  end

  # Apply status filter using exists for relationship filtering like SearchLive
  defp apply_status_filter(query, nil), do: query
  defp apply_status_filter(query, ""), do: query

  defp apply_status_filter(query, status_filter) do
    import Ash.Query
    
    case Integer.parse(status_filter) do
      {status_code, ""} ->
        # Use exists to filter requests that have a response with the specified status code
        filter(query, exists(response, status_code == ^status_code))
        
      _ ->
        # Handle status ranges like "2xx", "4xx" etc.
        case status_filter do
          "2xx" ->
            filter(query, exists(response, status_code >= 200 and status_code < 300))
            
          "3xx" ->
            filter(query, exists(response, status_code >= 300 and status_code < 400))
            
          "4xx" ->
            filter(query, exists(response, status_code >= 400 and status_code < 500))
            
          "5xx" ->
            filter(query, exists(response, status_code >= 500 and status_code < 600))
            
          _ ->
            query
        end
    end
  end

  # Apply all filter using full-text search like SearchLive
  defp apply_all_filter(query, nil), do: query
  defp apply_all_filter(query, ""), do: query
  
  defp apply_all_filter(query, search_str) do
    import Ash.Query
    
    # Use the full-text search vector for best performance
    search_query =
      search_str
      |> String.split(~r/[|\s]+/)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&escape_tsquery_term/1)
      |> Enum.join(" | ")
      
    if search_query != "" do
      # Search in both request and response search vectors
      filter(
        query,
        fragment(
          "(? @@ to_tsquery('simple', ?) OR EXISTS (SELECT 1 FROM proxy_responses pr WHERE pr.request_id = ? AND pr.search_vector @@ to_tsquery('simple', ?)))",
          search_vector,
          ^search_query,
          id,
          ^search_query
        )
      )
    else
      query
    end
  end

  # Escape special characters for tsquery
  defp escape_tsquery_term(term) do
    term
    |> String.replace(~r/[\\:*!&|()<>]/, "")
    |> String.trim()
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
  defp format_results(requests) do
    Enum.map(requests, fn request ->
      # Get masked data
      masked_headers = DataMasker.mask_headers(request.headers)
      masked_query_params = DataMasker.mask_query_params(request.query_params)

      # Build base request data
      result = %{
        id: request.id,
        timestamp: request.requested_at,
        method: request.method,
        url: request.url,
        headers: masked_headers,
        query_params: masked_query_params,
        client_ip: request.client_ip,
        user_agent: request.user_agent
      }

      # Add body info if present
      result =
        if DataMasker.record_has_body?(request) do
          Map.merge(result, %{
            request_body: get_body_summary(request),
            request_body_size: request.body_size,
            request_content_type: request.content_type
          })
        else
          result
        end

      # Add response if present
      if request.response do
        response = request.response
        masked_response_headers = DataMasker.mask_headers(response.headers)

        response_data = %{
          status_code: response.status_code,
          response_headers: masked_response_headers,
          response_time_ms: response.response_time_ms,
          retry_count: response.retry_count
        }

        # Add response body info if present
        response_data =
          if DataMasker.record_has_body?(response) do
            Map.merge(response_data, %{
              response_body: get_body_summary(response),
              response_body_size: response.body_size,
              response_content_type: response.content_type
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

  # Get a summary of body content (first 500 chars for text, indicator for binary)
  defp get_body_summary(record) do
    case DataMasker.get_displayable_body_content(record) do
      {:ok, :text, content} ->
        # Return first 500 characters
        String.slice(content, 0, 500)

      {:ok, :binary, _hex} ->
        "[Binary content - #{format_file_size(record.body_size)}]"

      {:ok, :empty, _} ->
        nil

      {:error, _} ->
        "[Error loading body]"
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
