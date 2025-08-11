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
      - HTTP methods (array of strings like ["GET", "POST"])
      - Status codes (string like "200", "2xx", "4xx")
      - URL content (string, supports | for OR: "google|microsoft")
      - Query parameters (string, supports | for OR)
      - Headers content (string, supports | for OR)
      - Body content (string, supports | for OR)
      - Response time ranges (integers in milliseconds)
      - Body size filters (strings like ">100KB", "<1MB")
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

  # Build the Ash query with all filters applied
  defp build_filtered_query(arguments) do
    # Ensure limit is extracted properly
    limit = Map.get(arguments, :limit) || Map.get(arguments, "limit") || 100

    ProxyRequest
    |> Ash.Query.sort(requested_at: :desc)
    |> Ash.Query.limit(limit)
    |> Ash.Query.load(:response)
    |> apply_method_filter(arguments[:methods])
    |> apply_url_filter(arguments[:url_contains])
    |> apply_query_params_filter(arguments[:query_params_contain])
    |> apply_headers_filter(arguments[:headers_contain])
    |> apply_body_filter(arguments[:body_contains])
    |> apply_response_time_filter(arguments[:response_time_min], arguments[:response_time_max])
    |> apply_request_body_size_filter(arguments[:request_body_size])
    |> apply_response_body_size_filter(arguments[:response_body_size])
    |> apply_status_filter(arguments[:status])
  end

  # Apply method filter
  defp apply_method_filter(query, nil), do: query
  defp apply_method_filter(query, []), do: query

  defp apply_method_filter(query, methods) when is_list(methods) do
    Ash.Query.filter(query, method in ^methods)
  end

  # Apply URL filter with OR support
  defp apply_url_filter(query, nil), do: query
  defp apply_url_filter(query, ""), do: query

  defp apply_url_filter(query, url_filter) do
    search_terms = parse_or_terms(url_filter)

    # Build OR conditions for URL search
    Enum.reduce(search_terms, query, fn term, acc_query ->
      search_pattern = "%#{term}%"

      # Use Ash expression properly
      Ash.Query.filter(acc_query, fragment("LOWER(?) LIKE LOWER(?)", url, ^search_pattern))
    end)
  end

  # Apply query params filter
  defp apply_query_params_filter(query, nil), do: query
  defp apply_query_params_filter(query, ""), do: query

  defp apply_query_params_filter(query, params_filter) do
    search_terms = parse_or_terms(params_filter)

    # Search in the query_params JSONB field
    Enum.reduce(search_terms, query, fn term, acc_query ->
      search_pattern = "%#{term}%"

      Ash.Query.filter(
        acc_query,
        fragment("LOWER(CAST(? AS TEXT)) LIKE LOWER(?)", query_params, ^search_pattern)
      )
    end)
  end

  # Apply headers filter
  defp apply_headers_filter(query, nil), do: query
  defp apply_headers_filter(query, ""), do: query

  defp apply_headers_filter(query, headers_filter) do
    search_terms = parse_or_terms(headers_filter)

    Enum.reduce(search_terms, query, fn term, acc_query ->
      search_pattern = "%#{term}%"

      Ash.Query.filter(
        acc_query,
        fragment("LOWER(CAST(? AS TEXT)) LIKE LOWER(?)", headers, ^search_pattern)
      )
    end)
  end

  # Apply body filter (searches text_body field)
  defp apply_body_filter(query, nil), do: query
  defp apply_body_filter(query, ""), do: query

  defp apply_body_filter(query, body_filter) do
    search_terms = parse_or_terms(body_filter)

    Enum.reduce(search_terms, query, fn term, acc_query ->
      search_pattern = "%#{term}%"

      Ash.Query.filter(
        acc_query,
        fragment("LOWER(COALESCE(?, '')) LIKE LOWER(?)", text_body, ^search_pattern)
      )
    end)
  end

  # Apply response time filters
  defp apply_response_time_filter(query, nil, nil), do: query

  defp apply_response_time_filter(query, min, max) do
    query = if min, do: Ash.Query.filter(query, response.response_time_ms >= ^min), else: query
    if max, do: Ash.Query.filter(query, response.response_time_ms <= ^max), else: query
  end

  # Apply request body size filter
  defp apply_request_body_size_filter(query, nil), do: query
  defp apply_request_body_size_filter(query, ""), do: query

  defp apply_request_body_size_filter(query, size_filter) do
    case parse_size_filter(size_filter) do
      {:ok, :>, size_bytes} ->
        Ash.Query.filter(query, body_size > ^size_bytes)

      {:ok, :>=, size_bytes} ->
        Ash.Query.filter(query, body_size >= ^size_bytes)

      {:ok, :<, size_bytes} ->
        Ash.Query.filter(query, body_size < ^size_bytes)

      {:ok, :<=, size_bytes} ->
        Ash.Query.filter(query, body_size <= ^size_bytes)

      {:ok, :==, size_bytes} ->
        Ash.Query.filter(query, body_size == ^size_bytes)

      :error ->
        query
    end
  end

  # Apply response body size filter
  defp apply_response_body_size_filter(query, nil), do: query
  defp apply_response_body_size_filter(query, ""), do: query

  defp apply_response_body_size_filter(query, size_filter) do
    case parse_size_filter(size_filter) do
      {:ok, :>, size_bytes} ->
        Ash.Query.filter(query, response.body_size > ^size_bytes)

      {:ok, :>=, size_bytes} ->
        Ash.Query.filter(query, response.body_size >= ^size_bytes)

      {:ok, :<, size_bytes} ->
        Ash.Query.filter(query, response.body_size < ^size_bytes)

      {:ok, :<=, size_bytes} ->
        Ash.Query.filter(query, response.body_size <= ^size_bytes)

      {:ok, :==, size_bytes} ->
        Ash.Query.filter(query, response.body_size == ^size_bytes)

      :error ->
        query
    end
  end

  # Apply status filter
  defp apply_status_filter(query, nil), do: query
  defp apply_status_filter(query, ""), do: query

  defp apply_status_filter(query, status_filter) do
    case status_filter do
      "2xx" ->
        Ash.Query.filter(query, response.status_code >= 200 and response.status_code < 300)

      "3xx" ->
        Ash.Query.filter(query, response.status_code >= 300 and response.status_code < 400)

      "4xx" ->
        Ash.Query.filter(query, response.status_code >= 400 and response.status_code < 500)

      "5xx" ->
        Ash.Query.filter(query, response.status_code >= 500 and response.status_code < 600)

      specific_code ->
        case Integer.parse(specific_code) do
          {code, ""} ->
            Ash.Query.filter(query, response.status_code == ^code)

          _ ->
            query
        end
    end
  end

  # Parse OR terms from search string
  defp parse_or_terms(search_string) do
    search_string
    |> String.split("|")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&String.downcase/1)
  end

  # Parse size filter like ">100KB", "<1MB"
  defp parse_size_filter(input) when is_binary(input) do
    input = String.trim(input)

    {operator, rest} =
      cond do
        String.starts_with?(input, ">=") -> {:>=, String.slice(input, 2..-1//1)}
        String.starts_with?(input, "<=") -> {:<=, String.slice(input, 2..-1//1)}
        String.starts_with?(input, ">") -> {:>, String.slice(input, 1..-1//1)}
        String.starts_with?(input, "<") -> {:<, String.slice(input, 1..-1//1)}
        String.starts_with?(input, "=") -> {:==, String.slice(input, 1..-1//1)}
        true -> {:==, input}
      end

    case parse_size_with_unit(rest) do
      {:ok, bytes} -> {:ok, operator, bytes}
      :error -> :error
    end
  end

  # Parse size with unit
  defp parse_size_with_unit(input) when is_binary(input) do
    input = String.trim(input)
    upper_input = String.upcase(input)

    cond do
      String.ends_with?(upper_input, "GB") ->
        num_part = String.slice(input, 0..-3//1)

        case parse_number(num_part) do
          {:ok, num} -> {:ok, trunc(num * 1024 * 1024 * 1024)}
          :error -> :error
        end

      String.ends_with?(upper_input, "MB") ->
        num_part = String.slice(input, 0..-3//1)

        case parse_number(num_part) do
          {:ok, num} -> {:ok, trunc(num * 1024 * 1024)}
          :error -> :error
        end

      String.ends_with?(upper_input, "KB") ->
        num_part = String.slice(input, 0..-3//1)

        case parse_number(num_part) do
          {:ok, num} -> {:ok, trunc(num * 1024)}
          :error -> :error
        end

      String.ends_with?(upper_input, "B") ->
        num_part = String.slice(input, 0..-2//1)

        case parse_number(num_part) do
          {:ok, num} -> {:ok, trunc(num)}
          :error -> :error
        end

      true ->
        case parse_number(input) do
          {:ok, num} -> {:ok, trunc(num)}
          :error -> :error
        end
    end
  end

  defp parse_number(input) when is_binary(input) do
    input = String.trim(input)

    case Float.parse(input) do
      {num, ""} ->
        {:ok, num}

      _ ->
        case Integer.parse(input) do
          {num, ""} -> {:ok, num}
          _ -> :error
        end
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
