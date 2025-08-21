defmodule AliveProxyWeb.SearchLive do
  @moduledoc """
  LiveView for searching historical proxy requests and responses.
  """

  use AliveProxyWeb, :live_view
  require Logger
  alias AliveProxyWeb.Components.JsonFormatter

  on_mount {AliveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    Logger.info("[Search] Mounting SearchLive")

    # Load settings for timezone and masking
    settings = get_settings()
    timezone = get_timezone(settings)
    mask_headers = Map.get(settings, :mask_headers, [])
    mask_query_params = Map.get(settings, :mask_query_params, [])

    # Initialize filters
    initial_filters = %{
      "all" => "",
      "methods" => [],
      "status" => "",
      "url" => "",
      "query_params" => "",
      "headers" => "",
      "body" => "",
      "response_time_min" => "",
      "response_time_max" => "",
      "request_body_size" => "",
      "response_body_size" => "",
      "row_limit" => "100",
      "time_range" => "",
      "date_from" => "",
      "date_to" => ""
    }

    # Initialize with empty data
    socket =
      socket
      |> assign(:page_title, "Search History")
      |> assign(:current_scope, socket.assigns[:current_user])
      |> assign(:total_count, 0)
      |> assign(:displayed_count, 0)
      |> assign(:timezone, timezone)
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:active_filter_count, 0)
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:current_page, 1)
      |> assign(:per_page, get_row_limit(initial_filters))
      |> assign(:total_pages, 0)
      |> assign(:masking_enabled, true)
      |> assign(:mask_headers, mask_headers)
      |> assign(:mask_query_params, mask_query_params)
      |> stream(:request_pairs, [], reset: true)

    # Don't auto-load data, wait for user to click Search
    {:ok, socket}
  end

  @impl true
  def handle_event("search", _params, socket) do
    Logger.info("[Search] Performing search with filters: #{inspect(socket.assigns.filters)}")

    try do
      socket =
        socket
        # Clear expanded rows and reset to page 1 on new search
        |> assign(:expanded_rows, MapSet.new())
        |> assign(:current_page, 1)
        |> load_and_filter_data()

      {:noreply, socket}
    rescue
      e ->
        Logger.error("[Search] Error during search: #{inspect(e)}")
        Logger.error("[Search] Stacktrace: #{inspect(__STACKTRACE__)}")

        socket =
          socket
          |> put_flash(:error, "An error occurred during search. Please try again.")

        {:noreply, socket}
    end
  end

  def handle_event("update_filters", %{"filters" => filters}, socket) do
    Logger.info("[Search] Updating filters")

    # Update filter count
    active_count = count_active_filters(filters)

    # Check if page size changed
    old_page_size = get_row_limit(socket.assigns.filters)
    new_page_size = get_row_limit(filters)

    socket =
      socket
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:active_filter_count, active_count)
      |> then(fn s ->
        # Update page size if it changed
        if old_page_size != new_page_size do
          s |> assign(:per_page, new_page_size)
        else
          s
        end
      end)

    # Don't auto-search, wait for user to click Search button
    {:noreply, socket}
  end

  def handle_event("clear_filters", _params, socket) do
    initial_filters = %{
      "all" => "",
      "methods" => [],
      "status" => "",
      "url" => "",
      "query_params" => "",
      "headers" => "",
      "body" => "",
      "response_time_min" => "",
      "response_time_max" => "",
      "request_body_size" => "",
      "response_body_size" => "",
      "row_limit" => "100",
      "time_range" => "",
      "date_from" => "",
      "date_to" => ""
    }

    socket =
      socket
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:active_filter_count, 0)

    {:noreply, socket}
  end

  def handle_event("client_expanded_row", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    updated_rows = MapSet.put(expanded_rows, row_id)

    # Extract the actual request ID from the row ID (format: "pair-<request_id>")
    request_id = String.replace_prefix(row_id, "pair-", "")

    socket =
      socket
      |> assign(:expanded_rows, updated_rows)
      |> maybe_fetch_row_details(request_id)

    {:noreply, socket}
  end

  def handle_event("time_range_changed", %{"filters" => filters}, socket) do
    # When time range changes, clear custom date fields if not custom
    updated_filters =
      if filters["time_range"] != "custom" do
        filters
        |> Map.put("date_from", "")
        |> Map.put("date_to", "")
      else
        filters
      end

    socket =
      socket
      |> assign(:filters, updated_filters)
      |> assign(:filter_form, Phoenix.Component.to_form(%{"filters" => updated_filters}))

    {:noreply, socket}
  end

  def handle_event("next_page", _params, socket) do
    new_page = min(socket.assigns.current_page + 1, socket.assigns.total_pages)

    socket =
      socket
      |> assign(:current_page, new_page)
      |> load_and_filter_data()

    {:noreply, socket}
  end

  def handle_event("prev_page", _params, socket) do
    new_page = max(socket.assigns.current_page - 1, 1)

    socket =
      socket
      |> assign(:current_page, new_page)
      |> load_and_filter_data()

    {:noreply, socket}
  end

  def handle_event("goto_page", %{"page" => page_str}, socket) do
    case Integer.parse(page_str) do
      {page, _} ->
        new_page = page |> max(1) |> min(socket.assigns.total_pages)

        socket =
          socket
          |> assign(:current_page, new_page)
          |> load_and_filter_data()

        {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("client_collapsed_row", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    updated_rows = MapSet.delete(expanded_rows, row_id)

    # Extract request ID from row_id (format: "pair-<request_id>")
    request_id = String.replace_prefix(row_id, "pair-", "")

    # Update the stream item with collapsed state
    socket =
      case get_pair_from_db(request_id) do
        {:ok, pair} ->
          # Add the pair- prefix back and mark as collapsed
          socket
          |> stream_insert(:request_pairs, Map.merge(pair, %{id: row_id, expanded: false}))

        _ ->
          socket
      end

    {:noreply, assign(socket, :expanded_rows, updated_rows)}
  end

  def handle_event("prettify_body", params, socket) do
    body_id = params["body-id"]
    record_id = params["record-id"]
    record_type = params["record-type"]

    # Find the record to get the full content
    record = find_record_by_id_and_type(record_id, record_type)

    case record do
      nil ->
        {:noreply, socket}

      _ ->
        # Get the displayable content
        case AliveProxy.DataMasker.get_displayable_body_content(record) do
          {:ok, :text, content} ->
            # Try to prettify as JSON
            case JsonFormatter.prettify_json_colored(content) do
              {:ok, prettified} ->
                # Check if the JSON actually has nested JSON
                actual_has_nested =
                  case Jason.decode(content) do
                    {:ok, json} -> JsonFormatter.has_nested_json?(json)
                    _ -> false
                  end

                # Push event to update the display client-side
                socket =
                  push_event(socket, "update_body_display", %{
                    "body_id" => body_id,
                    "content" => prettified,
                    "is_prettified" => true,
                    "has_nested" => actual_has_nested
                  })

                {:noreply, socket}

              :error ->
                # Not JSON or prettification failed
                {:noreply, socket}
            end

          _ ->
            {:noreply, socket}
        end
    end
  end

  def handle_event("show_raw_body", %{"body-id" => body_id}, socket) do
    # Simply push event to restore raw content
    socket =
      push_event(socket, "update_body_display", %{
        "body_id" => body_id,
        "is_prettified" => false
      })

    {:noreply, socket}
  end

  def handle_event("expand_nested_json", params, socket) do
    body_id = params["body-id"]
    record_id = params["record-id"]
    record_type = params["record-type"]

    # Find the record to get the full content
    record = find_record_by_id_and_type(record_id, record_type)

    case record do
      nil ->
        {:noreply, socket}

      _ ->
        # Get the displayable content
        case AliveProxy.DataMasker.get_displayable_body_content(record) do
          {:ok, :text, content} ->
            # Try to prettify with nested expansion
            case JsonFormatter.prettify_json_with_nested(content, true) do
              {:ok, expanded} ->
                # Push event to update the display client-side
                socket =
                  push_event(socket, "update_body_display", %{
                    "body_id" => body_id,
                    "content" => expanded,
                    "is_expanded" => true,
                    "is_prettified" => true
                  })

                {:noreply, socket}

              :error ->
                # If expansion fails, show error
                socket = put_flash(socket, :error, "Failed to expand nested JSON")
                {:noreply, socket}
            end

          _ ->
            {:noreply, socket}
        end
    end
  end

  def handle_event("collapse_nested_json", %{"body-id" => body_id}, socket) do
    # Push event to collapse back to prettified state
    socket =
      push_event(socket, "update_body_display", %{
        "body_id" => body_id,
        "is_collapsed" => true
      })

    {:noreply, socket}
  end

  def handle_event("add_to_mocks", %{"request-id" => request_id}, socket) do
    # Load the request with its response (full data needed for mock creation)
    case AliveProxy.Proxy.ProxyRequest |> Ash.get(request_id) do
      {:ok, request} ->
        # Load the response
        request = Ash.load!(request, [:response])

        if request.response do
          # Create mock from request/response
          mock_params = %{
            name: nil,
            description: nil,
            enabled: true,
            method: request.method,
            url: request.url,
            request_headers: request.headers,
            query_params: request.query_params,
            request_text_body: request.text_body,
            request_binary_body: request.binary_body,
            request_body_file_path: request.body_file_path,
            request_content_type: request.content_type,
            request_body_size: request.body_size,
            request_storage_type: request.storage_type,
            request_is_truncated: request.is_truncated,
            status_code: request.response.status_code,
            response_headers: request.response.headers,
            response_text_body: request.response.text_body,
            response_binary_body: request.response.binary_body,
            response_body_file_path: request.response.body_file_path,
            response_content_type: request.response.content_type,
            response_body_size: request.response.body_size,
            response_storage_type: request.response.storage_type,
            response_is_truncated: request.response.is_truncated,
            response_time_ms: request.response.response_time_ms,
            client_ip: request.client_ip,
            user_agent: request.user_agent,
            created_from_request_id: request.id
          }

          case AliveProxy.Proxy.Mock.create(mock_params) do
            {:ok, _mock} ->
              socket = put_flash(socket, :info, "Mock created successfully")
              {:noreply, socket}

            {:error, _changeset} ->
              socket = put_flash(socket, :error, "Failed to create mock")
              {:noreply, socket}
          end
        else
          socket = put_flash(socket, :error, "No response available for this request")
          {:noreply, socket}
        end

      {:error, _} ->
        socket = put_flash(socket, :error, "Request not found")
        {:noreply, socket}
    end
  end

  def handle_event("download_body", %{"record-id" => record_id, "type" => type}, socket) do
    # Find the record directly from database
    record = find_record_by_id_and_type(record_id, type)

    case record do
      nil ->
        {:noreply, socket}

      %{storage_type: :file, body_file_path: file_path, content_type: content_type}
      when is_binary(file_path) ->
        # File-stored body - read from disk
        case File.read(file_path) do
          {:ok, content} ->
            filename = generate_download_filename(record, type)

            socket =
              socket
              |> push_event("download", %{
                "content" => Base.encode64(content),
                "filename" => filename,
                "content_type" => content_type || "application/octet-stream"
              })

            {:noreply, socket}

          {:error, _reason} ->
            socket = put_flash(socket, :error, "Failed to read body file from disk")
            {:noreply, socket}
        end

      %{storage_type: storage_type, content_type: content_type}
      when storage_type in [:inline_text, :inline_binary] ->
        # Inline-stored body
        content =
          case storage_type do
            :inline_text -> record.text_body || ""
            :inline_binary -> record.binary_body || ""
          end

        if is_binary(content) and byte_size(content) > 0 do
          filename = generate_download_filename(record, type)

          socket =
            socket
            |> push_event("download", %{
              "content" => Base.encode64(content),
              "filename" => filename,
              "content_type" => content_type || "application/octet-stream"
            })

          {:noreply, socket}
        else
          socket = put_flash(socket, :error, "No body content to download")
          {:noreply, socket}
        end

      _ ->
        socket = put_flash(socket, :error, "Cannot download body content")
        {:noreply, socket}
    end
  end

  defp load_and_filter_data(socket) do
    # Get page size from row_limit filter
    per_page = get_row_limit(socket.assigns.filters)
    Logger.info("[Search] Page size: #{per_page}")

    # Calculate date range from filters
    date_range = calculate_date_range(socket.assigns.filters, socket.assigns.timezone)
    Logger.info("[Search] Date range: #{inspect(date_range)}")

    # Get current page offset
    current_page = socket.assigns.current_page
    offset = (current_page - 1) * per_page

    # Build query with all filters applied at database level
    query = build_filtered_query(socket.assigns.filters, date_range)

    Logger.info(
      "[Search] Built query with filters: status=#{inspect(socket.assigns.filters["status"])}, methods=#{inspect(socket.assigns.filters["methods"])}, url=#{inspect(socket.assigns.filters["url"])}"
    )

    # Get total count (without pagination)
    total_count =
      case Ash.count(query, actor: :system, authorize?: false, timeout: 30_000) do
        {:ok, count} ->
          Logger.info("[Search] Total count from database: #{count}")
          count

        {:error, error} ->
          Logger.error("[Search] Failed to count results: #{inspect(error)}")
          0
      end

    # Get paginated results
    paginated_query =
      query
      |> Ash.Query.limit(per_page)
      |> Ash.Query.offset(offset)

    pairs =
      case Ash.read(paginated_query, actor: :system, authorize?: false, timeout: 60_000) do
        {:ok, requests} ->
          requests
          |> Enum.map(fn request ->
            %{
              id: "pair-#{request.id}",
              request: request,
              response: request.response
            }
          end)
          # Apply filters that can't be done in database
          |> apply_complex_filters(socket.assigns.filters)

        {:error, error} ->
          Logger.error("[Search] Failed to load requests: #{inspect(error)}")
          []
      end

    Logger.info(
      "[Search] Loaded #{length(pairs)} pairs for page #{current_page} (total: #{total_count})"
    )

    # Calculate pagination
    total_pages = max(1, div(total_count + per_page - 1, per_page))
    current_page = min(current_page, total_pages)

    socket
    |> stream(:request_pairs, pairs, reset: true)
    |> assign(:total_count, total_count)
    |> assign(:displayed_count, length(pairs))
    |> assign(:current_page, current_page)
    |> assign(:total_pages, total_pages)
    |> assign(:per_page, per_page)
  end

  # Build a filtered query with all search filters applied at the database level
  defp build_filtered_query(filters, date_range) do
    import Ash.Query

    query =
      AliveProxy.Proxy.ProxyRequest
      |> apply_date_filter(date_range)
      |> sort(requested_at: :desc)
      # Only load fields needed for table display
      |> select([
        :id,
        :method,
        :url,
        :requested_at,
        :body_size,
        :storage_type,
        :is_truncated
      ])
      |> load(
        response:
          select(AliveProxy.Proxy.ProxyResponse, [
            :id,
            :status_code,
            :response_time_ms,
            :responded_at,
            :body_size,
            :storage_type,
            :is_truncated
          ])
      )

    # Apply database-level filters where possible
    query =
      case filters["methods"] do
        methods when is_list(methods) and methods != [] ->
          filter(query, method in ^methods)

        _ ->
          query
      end

    # Apply URL filter
    query =
      case filters["url"] do
        url when is_binary(url) and url != "" ->
          # Use ilike for case-insensitive partial matching
          filter(query, ilike(url, ^"%#{url}%"))

        _ ->
          query
      end

    # Apply status filter using exists for relationship filtering
    query =
      case filters["status"] do
        status when is_binary(status) and status != "" ->
          case Integer.parse(status) do
            {status_code, ""} ->
              # Use exists to filter requests that have a response with the specified status code
              filter(query, exists(response, status_code == ^status_code))

            _ ->
              # Skip non-integer status filters
              query
          end

        _ ->
          query
      end

    # Apply response time filters
    query =
      query
      |> apply_response_time_filter(filters["response_time_min"], filters["response_time_max"])

    # Apply request body size filter
    query =
      case parse_body_size(filters["request_body_size"]) do
        {:ok, operator, size} ->
          apply_size_filter(query, :body_size, operator, size)

        _ ->
          query
      end

    # Apply response body size filter
    query =
      case parse_body_size(filters["response_body_size"]) do
        {:ok, operator, size} ->
          # For response body size, we need to use exists
          case operator do
            :gt -> filter(query, exists(response, body_size > ^size))
            :lt -> filter(query, exists(response, body_size < ^size))
            :eq -> filter(query, exists(response, body_size == ^size))
            _ -> query
          end

        _ ->
          query
      end

    # Apply text search filters using PostgreSQL features
    query =
      query
      |> apply_headers_filter(filters["headers"])
      |> apply_query_params_filter(filters["query_params"])
      |> apply_body_filter(filters["body"])
      |> apply_all_filter(filters["all"])

    query
  end

  # Apply response time filtering at database level
  defp apply_response_time_filter(query, nil, nil), do: query
  defp apply_response_time_filter(query, "", ""), do: query

  defp apply_response_time_filter(query, min_str, max_str) do
    import Ash.Query

    min_ms =
      case min_str do
        nil ->
          nil

        "" ->
          nil

        str ->
          case Integer.parse(str) do
            {ms, _} -> ms
            _ -> nil
          end
      end

    max_ms =
      case max_str do
        nil ->
          nil

        "" ->
          nil

        str ->
          case Integer.parse(str) do
            {ms, _} -> ms
            _ -> nil
          end
      end

    query =
      if min_ms do
        filter(query, exists(response, response_time_ms >= ^min_ms))
      else
        query
      end

    if max_ms do
      filter(query, exists(response, response_time_ms <= ^max_ms))
    else
      query
    end
  end

  # Parse body size filter string (e.g., ">100KB", "<1MB", "500B")
  defp parse_body_size(nil), do: :error
  defp parse_body_size(""), do: :error

  defp parse_body_size(size_str) do
    import Ash.Query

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

  # Apply size filter at database level
  defp apply_size_filter(query, :body_size, operator, size) do
    import Ash.Query

    case operator do
      :gt -> filter(query, body_size > ^size)
      :lt -> filter(query, body_size < ^size)
      :eq -> filter(query, body_size == ^size)
      _ -> query
    end
  end

  # Database-level filter for headers (JSON search)
  defp apply_headers_filter(query, nil), do: query
  defp apply_headers_filter(query, ""), do: query

  defp apply_headers_filter(query, search_str) do
    search_terms = parse_or_terms(search_str)

    # Search both request and response headers
    Enum.reduce(search_terms, query, fn term, acc_query ->
      pattern = "%#{String.downcase(term)}%"
      import Ash.Query
      # Search in both request and response headers
      # Use Ash field references which will be properly aliased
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

  # Database-level filter for query params (JSON search)
  defp apply_query_params_filter(query, nil), do: query
  defp apply_query_params_filter(query, ""), do: query

  defp apply_query_params_filter(query, search_str) do
    search_terms = parse_or_terms(search_str)

    Enum.reduce(search_terms, query, fn term, acc_query ->
      pattern = "%#{String.downcase(term)}%"
      import Ash.Query
      # Similar issue - JSONB text casting doesn't use GIN index well
      filter(acc_query, fragment("CAST(? AS TEXT) ILIKE ?", query_params, ^pattern))
    end)
  end

  # Database-level filter for body content
  defp apply_body_filter(query, nil), do: query
  defp apply_body_filter(query, ""), do: query

  defp apply_body_filter(query, search_str) do
    search_terms = parse_or_terms(search_str)

    Enum.reduce(search_terms, query, fn term, acc_query ->
      pattern = "%#{term}%"
      import Ash.Query
      # Search in both request and response bodies
      # Using EXISTS for response body search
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

  # Database-level "all" filter using full-text search
  defp apply_all_filter(query, nil), do: query
  defp apply_all_filter(query, ""), do: query

  defp apply_all_filter(query, search_str) do
    # Use the full-text search vector for best performance
    # Convert search terms to tsquery format
    search_query =
      search_str
      # Split on | or whitespace
      |> String.split(~r/[|\s]+/)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&escape_tsquery_term/1)
      # OR logic for multiple terms
      |> Enum.join(" | ")

    if search_query != "" do
      import Ash.Query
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
    # Remove special tsquery characters
    |> String.replace(~r/[\\:*!&|()<>]/, "")
    |> String.trim()
  end

  # Now we only need minimal in-memory filtering for edge cases
  defp apply_complex_filters(pairs, _filters) do
    # All filters are now handled at database level
    pairs
  end

  defp get_settings do
    case AliveProxy.Proxy.Settings.read(actor: :system, authorize?: false) do
      {:ok, [settings]} -> settings
      {:ok, [settings | _]} -> settings
      {:ok, []} -> %{}
      _ -> %{}
    end
  end

  defp get_timezone(settings) do
    case settings do
      %{timezone: tz} when is_binary(tz) -> tz
      _ -> "UTC"
    end
  end

  @impl true

  # Pagination helper to generate page links
  defp pagination_links(_current_page, total_pages) when total_pages <= 7 do
    1..total_pages |> Enum.to_list()
  end

  defp pagination_links(current_page, total_pages) do
    # Show first page, last page, current page, and 2 pages on each side
    # Always show page 1
    pages = [1]

    # Add ellipsis if needed
    pages =
      if current_page > 4 do
        pages ++ ["..."]
      else
        pages
      end

    # Add pages around current page
    start_page = max(2, current_page - 2)
    end_page = min(total_pages - 1, current_page + 2)

    pages = pages ++ (start_page..end_page |> Enum.to_list())

    # Add ellipsis if needed
    pages =
      if current_page < total_pages - 3 do
        pages ++ ["..."]
      else
        pages
      end

    # Always show last page
    if total_pages > 1 do
      pages ++ [total_pages]
    else
      pages
    end
  end

  # Filter helper functions - get page size from row_limit filter
  defp get_row_limit(filters) do
    case Integer.parse(filters["row_limit"] || "100") do
      {limit, _} when limit in [20, 50, 100, 200, 500] -> limit
      {limit, _} when limit > 0 and limit <= 1000 -> limit
      _ -> 100
    end
  end

  # Calculate date range from filters
  defp calculate_date_range(filters, timezone) do
    case filters["time_range"] do
      "custom" ->
        # Use custom date range
        from_date = parse_datetime(filters["date_from"], timezone)
        to_date = parse_datetime(filters["date_to"], timezone)
        {from_date, to_date}

      "" ->
        # No date filter
        {nil, nil}

      nil ->
        # No date filter
        {nil, nil}

      time_range ->
        # Calculate relative time range
        now = DateTime.utc_now()
        from_date = calculate_relative_time(now, time_range)
        {from_date, now}
    end
  end

  # Parse datetime string from HTML datetime-local input
  defp parse_datetime("", _timezone), do: nil
  defp parse_datetime(nil, _timezone), do: nil

  defp parse_datetime(datetime_str, timezone) do
    case NaiveDateTime.from_iso8601(datetime_str <> ":00") do
      {:ok, naive_dt} ->
        # Convert from local timezone to UTC
        case DateTime.from_naive(naive_dt, timezone) do
          {:ok, dt} -> DateTime.shift_zone!(dt, "Etc/UTC")
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # Calculate relative time from now
  defp calculate_relative_time(now, time_range) do
    case parse_time_range(time_range) do
      {amount, :minutes} ->
        DateTime.add(now, -amount * 60, :second)

      {amount, :hours} ->
        DateTime.add(now, -amount * 3600, :second)

      {amount, :days} ->
        DateTime.add(now, -amount * 86400, :second)

      _ ->
        nil
    end
  end

  # Parse time range string like "5m", "1h", "3d"
  defp parse_time_range(time_range) do
    case Regex.run(~r/^(\d+)([mhd])$/, time_range) do
      [_, amount_str, unit] ->
        amount = String.to_integer(amount_str)

        unit_atom =
          case unit do
            "m" -> :minutes
            "h" -> :hours
            "d" -> :days
          end

        {amount, unit_atom}

      _ ->
        nil
    end
  end

  # Apply date filter to query
  defp apply_date_filter(query, {nil, nil}), do: query

  defp apply_date_filter(query, {from_date, to_date}) do
    import Ash.Query

    query
    |> then(fn q ->
      if from_date do
        # Use Ash filter macro syntax
        filter(q, requested_at >= ^from_date)
      else
        q
      end
    end)
    |> then(fn q ->
      if to_date do
        # Use Ash filter macro syntax
        filter(q, requested_at <= ^to_date)
      else
        q
      end
    end)
  end

  defp count_active_filters(filters) do
    filters
    |> Enum.count(fn
      {"methods", methods} -> methods != nil and methods != []
      {"row_limit", _} -> false
      {_, value} -> value != nil and value != ""
    end)
  end

  # Helper functions for filters
  defp parse_or_terms(query) do
    query
    |> String.split("|")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  # Helper function to find record by ID and type
  defp find_record_by_id_and_type(record_id, "request") do
    AliveProxy.Proxy.ProxyRequest
    |> Ash.get!(record_id)
  rescue
    _ -> nil
  end

  defp find_record_by_id_and_type(record_id, "response") do
    AliveProxy.Proxy.ProxyResponse
    |> Ash.get!(record_id)
  rescue
    _ -> nil
  end

  defp find_record_by_id_and_type(_, _), do: nil

  # Generate download filename
  defp generate_download_filename(record, type) do
    timestamp = DateTime.utc_now() |> DateTime.to_unix()
    "#{type}_#{record.id}_#{timestamp}.dat"
  end

  # Helper to get a pair from the database
  defp get_pair_from_db(request_id) do
    case AliveProxy.Proxy.ProxyRequest
         |> Ash.get(request_id, actor: :system, authorize?: false) do
      {:ok, request} ->
        case Ash.load(request, [:response], actor: :system, authorize?: false) do
          {:ok, loaded_request} ->
            {:ok,
             %{
               id: "pair-#{loaded_request.id}",
               request: loaded_request,
               response: loaded_request.response
             }}

          _ ->
            {:error, :load_failed}
        end

      _ ->
        {:error, :not_found}
    end
  end

  # Helper function to fetch full details for an expanded row
  defp maybe_fetch_row_details(socket, request_id) do
    row_id = "pair-#{request_id}"

    # Fetch full details for the request - don't use select so we get ALL fields
    case AliveProxy.Proxy.ProxyRequest
         |> Ash.get(request_id, actor: :system, authorize?: false) do
      {:ok, detailed_request} ->
        # Load the relationships
        case Ash.load(detailed_request, [:user, :response], actor: :system, authorize?: false) do
          {:ok, loaded_request} ->
            # Store the detailed data with expanded state
            detailed_pair = %{
              id: row_id,
              request: loaded_request,
              response: loaded_request.response,
              # Mark as expanded
              expanded: true
            }

            # Update the stream item with the detailed data
            socket
            |> stream_insert(:request_pairs, detailed_pair)

          {:error, _} ->
            socket
        end

      {:error, _} ->
        socket
    end
  end
end
