defmodule AliveProxyWeb.SearchLive do
  @moduledoc """
  LiveView for searching historical proxy requests and responses.
  """

  use AliveProxyWeb, :live_view
  require Logger

  on_mount {AliveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    Logger.info("[Search] Mounting SearchLive")

    # Load settings for timezone
    settings = get_settings()
    timezone = get_timezone(settings)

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

    {:noreply, assign(socket, :expanded_rows, updated_rows)}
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
            case prettify_json(content) do
              {:ok, prettified} ->
                # Check if the JSON actually has nested JSON
                actual_has_nested =
                  case Jason.decode(content) do
                    {:ok, json} -> has_nested_json?(json)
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
            case prettify_json_with_nested(content, true) do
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
      |> load(:response)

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
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div
        class="min-h-screen bg-gray-50 dark:bg-gray-900"
        phx-hook="Download"
        id="search-download-hook"
      >
        <div class="w-full px-4 py-2">
          <div class="mb-4">
            <h1 class="text-2xl font-bold text-gray-900 dark:text-white">
              Search History
            </h1>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
              Search and filter through historical proxy requests and responses
            </p>
          </div>

          <%!-- Filter Panel --%>
          <div class="mb-6 bg-white dark:bg-gray-800 shadow-sm rounded-lg p-4">
            <.form for={@filter_form} phx-change="update_filters" phx-submit="search" id="filter-form">
              <div class="grid grid-cols-1 md:grid-cols-3 lg:grid-cols-9 gap-4">
                <%!-- Method Filter --%>
                <div class="row-span-2">
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                    Methods
                  </label>
                  <div class="space-y-2 max-h-[7.5rem] overflow-y-auto border border-gray-300 rounded-md p-2 bg-white dark:bg-gray-700 dark:border-gray-600">
                    <%= for method <- ["GET", "POST", "PUT", "DELETE", "PATCH", "OPTIONS", "HEAD", "CONNECT"] do %>
                      <label class="flex items-center space-x-2 text-sm">
                        <input
                          type="checkbox"
                          name="filters[methods][]"
                          value={method}
                          checked={method in (@filters["methods"] || [])}
                          class="rounded text-blue-600 focus:ring-blue-500"
                        />
                        <span class="text-gray-700 dark:text-gray-300">{method}</span>
                      </label>
                    <% end %>
                  </div>
                </div>

                <%!-- All Filter --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    All
                  </label>
                  <input
                    type="text"
                    name="filters[all]"
                    value={@filters["all"] || ""}
                    placeholder="Search everything... (use | for OR)"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- URL Filter --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    URL
                  </label>
                  <input
                    type="text"
                    name="filters[url]"
                    value={@filters["url"] || ""}
                    placeholder="Search URL..."
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Status Filter --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    Status
                  </label>
                  <input
                    type="text"
                    name="filters[status]"
                    value={@filters["status"] || ""}
                    placeholder="e.g., 200, 4xx"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Query Params Filter --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    Query Params
                  </label>
                  <input
                    type="text"
                    name="filters[query_params]"
                    value={@filters["query_params"] || ""}
                    placeholder="e.g., param=value"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Headers Filter --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    Headers
                  </label>
                  <input
                    type="text"
                    name="filters[headers]"
                    value={@filters["headers"] || ""}
                    placeholder="e.g., Content-Type"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Body Filter --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    Body
                  </label>
                  <input
                    type="text"
                    name="filters[body]"
                    value={@filters["body"] || ""}
                    placeholder="Search in body..."
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Response Time Min --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    Min Time (ms)
                  </label>
                  <input
                    type="number"
                    name="filters[response_time_min]"
                    value={@filters["response_time_min"] || ""}
                    placeholder="0"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Response Time Max --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    Max Time (ms)
                  </label>
                  <input
                    type="number"
                    name="filters[response_time_max]"
                    value={@filters["response_time_max"] || ""}
                    placeholder="10000"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Request Body Size --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    Req Size
                  </label>
                  <input
                    type="text"
                    name="filters[request_body_size]"
                    value={@filters["request_body_size"] || ""}
                    placeholder="e.g., >1KB"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Response Body Size --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    Resp Size
                  </label>
                  <input
                    type="text"
                    name="filters[response_body_size]"
                    value={@filters["response_body_size"] || ""}
                    placeholder="e.g., <100KB"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Page Size --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    Page Size
                  </label>
                  <select
                    name="filters[row_limit]"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  >
                    <option value="20" selected={@filters["row_limit"] == "20"}>20</option>
                    <option value="50" selected={@filters["row_limit"] == "50"}>50</option>
                    <option
                      value="100"
                      selected={@filters["row_limit"] == "100" || @filters["row_limit"] == nil}
                    >
                      100
                    </option>
                    <option value="200" selected={@filters["row_limit"] == "200"}>200</option>
                    <option value="500" selected={@filters["row_limit"] == "500"}>500</option>
                  </select>
                </div>
              </div>

              <%!-- Date Range Filters - Second Row --%>
              <div class="mt-4 grid grid-cols-1 md:grid-cols-2 lg:grid-cols-6 gap-4">
                <%!-- Time Range Selector --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    Time Range
                  </label>
                  <select
                    name="filters[time_range]"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                    phx-change="time_range_changed"
                  >
                    <option value="">All Time</option>
                    <option value="5m" selected={@filters["time_range"] == "5m"}>
                      Last 5 minutes
                    </option>
                    <option value="15m" selected={@filters["time_range"] == "15m"}>
                      Last 15 minutes
                    </option>
                    <option value="30m" selected={@filters["time_range"] == "30m"}>
                      Last 30 minutes
                    </option>
                    <option value="1h" selected={@filters["time_range"] == "1h"}>Last 1 hour</option>
                    <option value="3h" selected={@filters["time_range"] == "3h"}>Last 3 hours</option>
                    <option value="6h" selected={@filters["time_range"] == "6h"}>Last 6 hours</option>
                    <option value="12h" selected={@filters["time_range"] == "12h"}>
                      Last 12 hours
                    </option>
                    <option value="24h" selected={@filters["time_range"] == "24h"}>
                      Last 24 hours
                    </option>
                    <option value="3d" selected={@filters["time_range"] == "3d"}>Last 3 days</option>
                    <option value="7d" selected={@filters["time_range"] == "7d"}>Last 7 days</option>
                    <option value="custom" selected={@filters["time_range"] == "custom"}>
                      Custom Range
                    </option>
                  </select>
                </div>

                <%!-- Custom Time Value (shown when relative time selected) --%>
                <div :if={@filters["time_range"] not in ["", "custom", nil]} style="display: none;">
                  <!-- This is a placeholder for alignment when using preset ranges -->
                </div>

                <%!-- From Date --%>
                <div :if={@filters["time_range"] == "custom"}>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    From Date
                  </label>
                  <input
                    type="datetime-local"
                    name="filters[date_from]"
                    value={@filters["date_from"] || ""}
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- To Date --%>
                <div :if={@filters["time_range"] == "custom"}>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                    To Date
                  </label>
                  <input
                    type="datetime-local"
                    name="filters[date_to]"
                    value={@filters["date_to"] || ""}
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Timezone Display --%>
                <div class="col-span-1 lg:col-span-3 flex items-end">
                  <div class="text-sm text-gray-600 dark:text-gray-400">
                    <.icon name="hero-clock" class="w-4 h-4 inline-block mr-1" />
                    Timezone: {@timezone}
                  </div>
                </div>
              </div>

              <div class="mt-4 flex justify-between items-center">
                <div class="text-sm text-gray-600 dark:text-gray-400">
                  Showing {@displayed_count} of {@total_count} results
                  <span
                    :if={@active_filter_count > 0}
                    class="ml-2 px-2 py-1 text-xs bg-blue-600 text-white rounded-full"
                  >
                    {@active_filter_count} active filters
                  </span>
                </div>
                <div class="flex items-center space-x-2">
                  <button
                    type="button"
                    phx-click="clear_filters"
                    class="px-4 py-2 bg-gray-600 text-white rounded-md hover:bg-gray-700 focus:outline-none focus:ring-2 focus:ring-gray-500"
                  >
                    Clear Filters
                  </button>
                  <button
                    type="submit"
                    phx-disable-with="Searching..."
                    class="px-4 py-2 min-w-[120px] bg-blue-600 text-white rounded-md hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500"
                  >
                    <.icon name="hero-magnifying-glass" class="w-4 h-4 mr-1 inline" /> Search
                  </button>
                </div>
              </div>
            </.form>
          </div>

          <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg overflow-hidden">
            <div class="overflow-x-auto">
              <table class="w-full table-fixed divide-y divide-gray-200 dark:divide-gray-700">
                <thead class="bg-gray-50 dark:bg-gray-700">
                  <tr>
                    <th class="w-48 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                      Timestamp
                    </th>
                    <th class="w-24 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                      Method
                    </th>
                    <th class="min-w-0 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                      URL
                    </th>
                    <th class="w-20 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                      Status
                    </th>
                    <th class="w-24 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                      Time
                    </th>
                    <th class="w-52 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                      Size
                    </th>
                  </tr>
                </thead>
                <tbody
                  id="request-pairs-stream"
                  phx-update="stream"
                  phx-hook="RowExpander"
                  class="bg-white dark:bg-gray-800 divide-y divide-gray-200 dark:divide-gray-700"
                >
                  <tr
                    :for={{dom_id, pair} <- @streams.request_pairs}
                    id={dom_id}
                    data-row-id={pair.id}
                    class="group transition-colors duration-150 hover:bg-gray-50 dark:hover:bg-gray-700"
                  >
                    <td colspan="6" class="p-0">
                      <!-- Main row content using table layout for perfect alignment -->
                      <div class="main-row-content table table-fixed w-full cursor-pointer">
                        <div class="table-cell w-48 px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400 align-middle">
                          {format_timestamp(pair.request.requested_at, @timezone)}
                        </div>
                        <div class="table-cell w-24 px-6 py-4 whitespace-nowrap align-middle">
                          <span class={[
                            "px-2 py-1 text-xs font-medium rounded-full",
                            method_badge_class(pair.request.method)
                          ]}>
                            {pair.request.method}
                          </span>
                        </div>
                        <div class="table-cell px-6 py-4 text-sm text-gray-900 dark:text-white font-mono align-middle">
                          <div class="truncate">
                            <span class="cursor-help" title={pair.request.url}>
                              {pair.request.url}
                            </span>
                          </div>
                        </div>
                        <div class="table-cell w-20 px-6 py-4 whitespace-nowrap align-middle">
                          <span
                            :if={pair.response}
                            class={[
                              "px-2 py-1 text-xs font-medium rounded-full",
                              status_badge_class(pair.response.status_code)
                            ]}
                          >
                            {pair.response.status_code}
                          </span>
                          <span :if={!pair.response} class="text-gray-400 text-sm">-</span>
                        </div>
                        <div class="table-cell w-24 px-6 py-4 whitespace-nowrap text-sm text-gray-900 dark:text-white align-middle">
                          <span :if={pair.response}>
                            {format_duration(pair.response.response_time_ms)}
                          </span>
                          <span :if={!pair.response}>-</span>
                        </div>
                        <div class="table-cell w-52 px-6 py-4 whitespace-nowrap text-sm text-gray-900 dark:text-white align-middle">
                          {body_sizes_display(pair)}
                        </div>
                      </div>
                      
    <!-- Expanded details (always in DOM, hidden by default) -->
                      <div
                        class="row-details px-6 py-4 border-t border-gray-200 dark:border-gray-700"
                        style="display: none;"
                      >
                        <!-- Collapse header -->
                        <div class="flex items-center mb-4">
                          <button
                            type="button"
                            class="collapse-btn flex items-center px-3 py-1.5 text-xs text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-600 rounded-md border border-gray-300 dark:border-gray-600 hover:border-gray-400 dark:hover:border-gray-500 transition-all duration-150 mr-3"
                            title="Collapse details"
                            aria-label="Collapse row details"
                          >
                            <.icon name="hero-chevron-up" class="w-3.5 h-3.5 mr-1" />
                            <span class="hidden sm:inline">Collapse</span>
                          </button>
                          <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                            Request & Response Details
                          </h3>
                        </div>
                        <!-- Existing details -->
                        <.row_details pair={pair} timezone={@timezone} />
                      </div>
                    </td>
                  </tr>
                </tbody>
              </table>
              <div :if={@displayed_count == 0} class="text-center py-8 text-gray-500">
                No results to display
              </div>
            </div>

            <%!-- Pagination Controls --%>
            <div
              :if={@displayed_count > 0 && @total_pages > 1}
              class="px-4 py-3 flex items-center justify-between border-t border-gray-200 dark:border-gray-700 sm:px-6"
            >
              <div class="flex-1 flex justify-between sm:hidden">
                <button
                  type="button"
                  phx-click="prev_page"
                  disabled={@current_page == 1}
                  class="relative inline-flex items-center px-4 py-2 border border-gray-300 dark:border-gray-600 text-sm font-medium rounded-md text-gray-700 dark:text-gray-300 bg-white dark:bg-gray-800 hover:bg-gray-50 dark:hover:bg-gray-700 disabled:opacity-50 disabled:cursor-not-allowed"
                >
                  Previous
                </button>
                <button
                  type="button"
                  phx-click="next_page"
                  disabled={@current_page == @total_pages}
                  class="ml-3 relative inline-flex items-center px-4 py-2 border border-gray-300 dark:border-gray-600 text-sm font-medium rounded-md text-gray-700 dark:text-gray-300 bg-white dark:bg-gray-800 hover:bg-gray-50 dark:hover:bg-gray-700 disabled:opacity-50 disabled:cursor-not-allowed"
                >
                  Next
                </button>
              </div>
              <div class="hidden sm:flex-1 sm:flex sm:items-center sm:justify-between">
                <div>
                  <p class="text-sm text-gray-700 dark:text-gray-300">
                    Showing page <span class="font-medium">{@current_page}</span>
                    of <span class="font-medium">{@total_pages}</span>
                    <span class="ml-2">
                      ({(@current_page - 1) * @per_page + 1} - {min(
                        @current_page * @per_page,
                        @displayed_count
                      )} of {@displayed_count} results)
                    </span>
                  </p>
                </div>
                <div>
                  <nav
                    class="relative z-0 inline-flex rounded-md shadow-sm -space-x-px"
                    aria-label="Pagination"
                  >
                    <button
                      type="button"
                      phx-click="prev_page"
                      disabled={@current_page == 1}
                      class="relative inline-flex items-center px-2 py-2 rounded-l-md border border-gray-300 dark:border-gray-600 bg-white dark:bg-gray-800 text-sm font-medium text-gray-500 dark:text-gray-400 hover:bg-gray-50 dark:hover:bg-gray-700 disabled:opacity-50 disabled:cursor-not-allowed"
                    >
                      <span class="sr-only">Previous</span>
                      <.icon name="hero-chevron-left" class="h-5 w-5" />
                    </button>

                    <%= for page <- pagination_links(@current_page, @total_pages) do %>
                      <%= if page == "..." do %>
                        <span class="relative inline-flex items-center px-4 py-2 border border-gray-300 dark:border-gray-600 bg-white dark:bg-gray-800 text-sm font-medium text-gray-700 dark:text-gray-300">
                          ...
                        </span>
                      <% else %>
                        <button
                          type="button"
                          phx-click="goto_page"
                          phx-value-page={page}
                          class={[
                            "relative inline-flex items-center px-4 py-2 border text-sm font-medium",
                            if(page == @current_page,
                              do:
                                "z-10 bg-blue-50 dark:bg-blue-900 border-blue-500 text-blue-600 dark:text-blue-300",
                              else:
                                "bg-white dark:bg-gray-800 border-gray-300 dark:border-gray-600 text-gray-500 dark:text-gray-400 hover:bg-gray-50 dark:hover:bg-gray-700"
                            )
                          ]}
                        >
                          {page}
                        </button>
                      <% end %>
                    <% end %>

                    <button
                      type="button"
                      phx-click="next_page"
                      disabled={@current_page == @total_pages}
                      class="relative inline-flex items-center px-2 py-2 rounded-r-md border border-gray-300 dark:border-gray-600 bg-white dark:bg-gray-800 text-sm font-medium text-gray-500 dark:text-gray-400 hover:bg-gray-50 dark:hover:bg-gray-700 disabled:opacity-50 disabled:cursor-not-allowed"
                    >
                      <span class="sr-only">Next</span>
                      <.icon name="hero-chevron-right" class="h-5 w-5" />
                    </button>
                  </nav>
                </div>
              </div>
            </div>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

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

  # Helper functions for formatting
  defp format_timestamp(timestamp, timezone) do
    case DateTime.shift_zone(timestamp, timezone) do
      {:ok, shifted} ->
        Calendar.strftime(shifted, "%Y-%m-%d %H:%M:%S")

      {:error, _} ->
        Calendar.strftime(timestamp, "%Y-%m-%d %H:%M:%S")
    end
  end

  defp format_duration(nil), do: "-"

  defp format_duration(ms) when is_number(ms) do
    cond do
      ms < 1000 -> "#{round(ms)}ms"
      ms < 60000 -> "#{Float.round(ms / 1000, 1)}s"
      true -> "#{Float.round(ms / 60000, 1)}m"
    end
  end

  defp format_duration(_), do: "-"

  defp format_size(nil), do: "-"

  defp format_size(bytes) when is_number(bytes) do
    cond do
      bytes < 1024 -> "#{bytes}B"
      bytes < 1024 * 1024 -> "#{Float.round(bytes / 1024, 1)}KB"
      bytes < 1024 * 1024 * 1024 -> "#{Float.round(bytes / (1024 * 1024), 1)}MB"
      true -> "#{Float.round(bytes / (1024 * 1024 * 1024), 1)}GB"
    end
  end

  defp format_size(_), do: "-"

  # Display helpers
  defp body_sizes_display(pair) do
    req_size = format_size(pair.request.body_size || 0)
    resp_size = if pair.response, do: format_size(pair.response.body_size || 0), else: "-"
    "↑ #{req_size} / ↓ #{resp_size}"
  end

  defp method_badge_class(method) do
    base = "bg-blue-100 text-blue-800 dark:bg-blue-900 dark:text-blue-200"

    case method do
      "GET" -> "bg-green-100 text-green-800 dark:bg-green-900 dark:text-green-200"
      "POST" -> "bg-blue-100 text-blue-800 dark:bg-blue-900 dark:text-blue-200"
      "PUT" -> "bg-yellow-100 text-yellow-800 dark:bg-yellow-900 dark:text-yellow-200"
      "DELETE" -> "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"
      "PATCH" -> "bg-orange-100 text-orange-800 dark:bg-orange-900 dark:text-orange-200"
      "OPTIONS" -> "bg-cyan-100 text-cyan-800 dark:bg-cyan-900 dark:text-cyan-200"
      "HEAD" -> "bg-indigo-100 text-indigo-800 dark:bg-indigo-900 dark:text-indigo-200"
      "CONNECT" -> "bg-purple-100 text-purple-800 dark:bg-purple-900 dark:text-purple-200"
      _ -> base
    end
  end

  defp status_badge_class(status_code) do
    cond do
      status_code == 0 ->
        "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"

      status_code >= 200 and status_code < 300 ->
        "bg-green-100 text-green-800 dark:bg-green-900 dark:text-green-200"

      status_code >= 300 and status_code < 400 ->
        "bg-yellow-100 text-yellow-800 dark:bg-yellow-900 dark:text-yellow-200"

      status_code >= 400 and status_code < 500 ->
        "bg-orange-100 text-orange-800 dark:bg-orange-900 dark:text-orange-200"

      status_code >= 500 ->
        "bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200"

      true ->
        "bg-gray-100 text-gray-800 dark:bg-gray-900 dark:text-gray-200"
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

  defp headers_to_searchable_string(nil), do: ""

  defp headers_to_searchable_string(headers) when is_map(headers) do
    headers
    |> Enum.map(fn {k, v} -> "#{k}: #{v}" end)
    |> Enum.join(" ")
  end

  defp headers_to_searchable_string(_), do: ""

  defp map_to_searchable_string(nil), do: ""

  defp map_to_searchable_string(map) when is_map(map) do
    map
    |> Enum.map(fn {k, v} -> "#{k}=#{v}" end)
    |> Enum.join(" ")
  end

  defp map_to_searchable_string(_), do: ""

  defp get_body_content(nil), do: ""
  defp get_body_content(%{text_body: text_body}) when is_binary(text_body), do: text_body
  defp get_body_content(%{binary_body: binary_body}) when is_binary(binary_body), do: binary_body
  defp get_body_content(_), do: ""

  # Row details component
  defp row_details(assigns) do
    ~H"""
    <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
      <!-- Request Details -->
      <div class="space-y-4">
        <h4 class="font-semibold text-gray-900 dark:text-white border-b pb-2">Request</h4>
        <div class="space-y-3">
          <div>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">URL:</span>
            <p class="mt-1 text-sm text-gray-900 dark:text-white font-mono break-all">
              {@pair.request.url}
            </p>
          </div>
          <div>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Requested At:</span>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400 font-mono">
              {format_timestamp(@pair.request.requested_at, @timezone)}
            </p>
          </div>
          <div :if={@pair.request.client_ip}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Client IP:</span>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
              {@pair.request.client_ip}
            </p>
          </div>
          <div :if={@pair.request.headers && map_size(@pair.request.headers) > 0}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Headers:</span>
            <div class="mt-1 bg-gray-50 dark:bg-gray-800 rounded p-3 max-h-48 overflow-y-auto">
              <dl class="text-xs space-y-1">
                <div :for={{key, value} <- @pair.request.headers} class="flex">
                  <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                    {key}:
                  </dt>
                  <dd class="text-gray-600 dark:text-gray-400 break-all">
                    {value}
                  </dd>
                </div>
              </dl>
            </div>
          </div>
          <div :if={@pair.request.query_params && map_size(@pair.request.query_params) > 0}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
              Query Parameters:
            </span>
            <div class="mt-1 bg-gray-50 dark:bg-gray-800 rounded p-3 max-h-48 overflow-y-auto">
              <dl class="text-xs space-y-1">
                <div :for={{key, value} <- @pair.request.query_params} class="flex">
                  <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                    {key}:
                  </dt>
                  <dd class="text-gray-600 dark:text-gray-400 break-all">
                    {value}
                  </dd>
                </div>
              </dl>
            </div>
          </div>
          <div :if={AliveProxy.DataMasker.record_has_body?(@pair.request)}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Body:</span>
            <.body_display_new record={@pair.request} />
          </div>
        </div>
      </div>
      
    <!-- Response Details -->
      <div class="space-y-4">
        <h4 class="font-semibold text-gray-900 dark:text-white border-b pb-2">Response</h4>
        <div :if={@pair.response} class="space-y-3">
          <div class="grid grid-cols-1 gap-4">
            <div>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Status:</span>
              <p class="mt-1">
                <.badge color={status_color(@pair.response.status_code)} variant="solid">
                  {format_status_code(@pair.response.status_code)}
                </.badge>
              </p>
            </div>
            <div>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Responded At:</span>
              <p class="mt-1 text-sm text-gray-600 dark:text-gray-400 font-mono">
                {format_timestamp(@pair.response.responded_at, @timezone)}
              </p>
            </div>
            <div>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Response Time:</span>
              <p class="mt-1 text-sm text-gray-900 dark:text-white">
                {format_response_time(@pair.response.response_time_ms)}
              </p>
            </div>
          </div>
          <div :if={@pair.response.retry_count > 0}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Retries:</span>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
              {@pair.response.retry_count}
            </p>
          </div>
          <div :if={@pair.response.headers && map_size(@pair.response.headers) > 0}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Headers:</span>
            <div class="mt-1 bg-gray-50 dark:bg-gray-800 rounded p-3 max-h-48 overflow-y-auto">
              <dl class="text-xs space-y-1">
                <div :for={{key, value} <- @pair.response.headers} class="flex">
                  <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                    {key}:
                  </dt>
                  <dd class="text-gray-600 dark:text-gray-400 break-all">
                    {value}
                  </dd>
                </div>
              </dl>
            </div>
          </div>
          <div :if={AliveProxy.DataMasker.record_has_body?(@pair.response)}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Body:</span>
            <.body_display_new record={@pair.response} />
          </div>
        </div>
        <div :if={!@pair.response} class="text-center py-8">
          <div class="text-gray-500 dark:text-gray-400">
            <.icon name="hero-x-circle" class="w-8 h-8 mx-auto mb-2" />
            <p>No response received</p>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp body_display_new(assigns) do
    # Determine if this is a request or response record based on the struct module
    record_type =
      case assigns.record.__struct__ do
        AliveProxy.Proxy.ProxyRequest -> "request"
        AliveProxy.Proxy.ProxyResponse -> "response"
        _ -> "unknown"
      end

    assigns = assign(assigns, :record_type, record_type)

    # Generate a unique ID for this body display
    body_id = "body-#{record_type}-#{assigns.record.id}"
    assigns = assign(assigns, :body_id, body_id)

    case AliveProxy.DataMasker.get_displayable_body_content(assigns.record) do
      {:ok, :text, content} ->
        assigns = assign(assigns, :content, content)
        assigns = assign(assigns, :content_type, :text)

        # Check if content might be JSON
        is_json = is_json_content?(assigns.record.content_type, content)
        assigns = assign(assigns, :is_json, is_json)

        # Check for nested JSON if this is JSON content
        has_nested =
          if is_json do
            case Jason.decode(content) do
              {:ok, json} -> has_nested_json?(json)
              _ -> false
            end
          else
            false
          end

        assigns = assign(assigns, :has_nested, has_nested)

        ~H"""
        <div class="text-body-display">
          <div
            :if={@record.is_truncated}
            class="mb-2 p-2 bg-yellow-100 dark:bg-yellow-900 border border-yellow-300 dark:border-yellow-700 rounded text-sm text-yellow-800 dark:text-yellow-200"
          >
            📄 Large content stored as file - Total size: {format_file_size(@record.body_size)}
            <span :if={@record.storage_type == :file} class="ml-2">
              <button
                class="underline hover:no-underline"
                phx-click="download_body"
                phx-value-record-id={@record.id}
                phx-value-type={@record_type}
              >
                Download full content
              </button>
            </span>
          </div>

          <div class="relative">
            <div :if={@is_json} class="absolute top-2 right-2 z-10 flex gap-1">
              <button
                type="button"
                phx-click="prettify_body"
                phx-value-body-id={@body_id}
                phx-value-record-id={@record.id}
                phx-value-record-type={@record_type}
                phx-value-has-nested={@has_nested}
                class="inline-flex items-center px-2 py-1 text-xs font-medium text-gray-700 bg-white hover:bg-gray-50 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600 border border-gray-300 dark:border-gray-600 rounded shadow-sm transition-colors duration-150"
                title="Prettify JSON"
              >
                <.icon name="hero-code-bracket" class="w-3 h-3 mr-1" /> Prettify
              </button>

              <button
                id={"expand-button-#{@body_id}"}
                style="display: none;"
                type="button"
                phx-click="expand_nested_json"
                phx-value-body-id={@body_id}
                phx-value-record-id={@record.id}
                phx-value-record-type={@record_type}
                phx-value-has-nested={@has_nested}
                class="inline-flex items-center px-2 py-1 text-xs font-medium text-purple-700 bg-purple-50 hover:bg-purple-100 dark:bg-purple-900 dark:text-purple-300 dark:hover:bg-purple-800 border border-purple-300 dark:border-purple-600 rounded shadow-sm transition-colors duration-150"
                title="Prettify nested JSON strings"
              >
                <.icon name="hero-arrows-pointing-out" class="w-3 h-3 mr-1" /> Prettify nested
              </button>
            </div>

            <pre
              id={@body_id}
              class="text-xs text-gray-600 dark:text-gray-400 bg-gray-50 dark:bg-gray-800 rounded p-3 max-h-96 overflow-auto whitespace-pre-wrap break-all"
              phx-hook="BodyDisplay"
              data-original-content={@content}
            ><%= @content %></pre>
          </div>

          <div :if={@record.storage_type == :file} class="mt-2 text-xs text-gray-500 dark:text-gray-400">
            Stored as file: {format_file_size(@record.body_size)} | Type: {@record.content_type ||
              "unknown"}
          </div>
        </div>
        """

      {:ok, :binary, hex_preview} ->
        assigns = assign(assigns, :hex_preview, hex_preview)

        ~H"""
        <div class="binary-body-display">
          <div class="mb-2 p-2 bg-blue-100 dark:bg-blue-900 border border-blue-300 dark:border-blue-700 rounded text-sm text-blue-800 dark:text-blue-200">
            📁 Binary content ({format_file_size(@record.body_size)}) - {@record.content_type ||
              "unknown type"}
            <span :if={@record.storage_type == :file} class="ml-2">
              <button
                class="underline hover:no-underline"
                phx-click="download_body"
                phx-value-record-id={@record.id}
                phx-value-type={@record_type}
              >
                Download
              </button>
            </span>
          </div>

          <div class="text-xs text-gray-500 dark:text-gray-400 mb-2">Hex preview (first 256 bytes):</div>
          <pre class="text-xs font-mono text-gray-600 dark:text-gray-400 bg-gray-900 dark:bg-gray-950 text-green-400 rounded p-3 max-h-64 overflow-auto"><%= @hex_preview %></pre>
        </div>
        """

      {:ok, :empty, _} ->
        ~H"""
        <div class="text-xs text-gray-500 dark:text-gray-400 italic">
          No body content
        </div>
        """

      {:error, reason} ->
        assigns = assign(assigns, :error_reason, reason)

        ~H"""
        <div class="text-xs text-red-600 dark:text-red-400">
          <div class="font-semibold">Error loading body content</div>
          <div class="text-xs text-gray-500 dark:text-gray-400 mt-1">
            <%= cond do %>
              <% @error_reason == :display_error -> %>
                Internal display error. Check logs for details.
              <% @error_reason == :file_not_found -> %>
                Body file not found on disk.
              <% is_atom(@error_reason) -> %>
                Error: {Atom.to_string(@error_reason)}
              <% true -> %>
                Error: {inspect(@error_reason)}
            <% end %>
          </div>
          <div class="text-xs text-gray-400 mt-1">
            Record type: {Map.get(assigns.record, :storage_type, "unknown")}
          </div>
        </div>
        """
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

  defp format_response_time(nil), do: "-"

  defp format_response_time(ms) when is_number(ms) do
    cond do
      ms < 1000 -> "#{round(ms)}ms"
      ms < 60000 -> "#{Float.round(ms / 1000, 1)}s"
      true -> "#{Float.round(ms / 60000, 1)}m"
    end
  end

  defp format_response_time(_), do: "-"

  defp format_status_code(0), do: "Failed"
  defp format_status_code(code), do: to_string(code)

  defp status_color(0), do: "red"
  defp status_color(code) when code in 200..299, do: "green"
  defp status_color(code) when code in 300..399, do: "yellow"
  defp status_color(code) when code in 400..499, do: "orange"
  defp status_color(code) when code >= 500, do: "red"
  defp status_color(_), do: "gray"

  # Check if content is likely JSON based on content type or content structure
  defp is_json_content?(content_type, content) when is_binary(content) do
    # Check content type first
    is_json_type = content_type && String.contains?(String.downcase(content_type), "json")

    if is_json_type do
      true
    else
      # Simple heuristic: check if it starts with { or [ after trimming
      trimmed = String.trim(content)
      String.starts_with?(trimmed, "{") || String.starts_with?(trimmed, "[")
    end
  end

  defp is_json_content?(_, _), do: false

  # Check if JSON contains any nested JSON strings
  defp has_nested_json?(json) when is_map(json) do
    Enum.any?(json, fn
      {_key, value} when is_binary(value) -> detect_nested_json(value)
      {_key, value} when is_map(value) -> has_nested_json?(value)
      {_key, value} when is_list(value) -> has_nested_json?(value)
      _ -> false
    end)
  end

  defp has_nested_json?(json) when is_list(json) do
    Enum.any?(json, fn
      value when is_binary(value) -> detect_nested_json(value)
      value when is_map(value) -> has_nested_json?(value)
      value when is_list(value) -> has_nested_json?(value)
      _ -> false
    end)
  end

  defp has_nested_json?(_), do: false

  # Detect if a string contains nested JSON
  defp detect_nested_json(str) when is_binary(str) do
    trimmed = String.trim(str)

    if String.starts_with?(trimmed, ["{", "["]) do
      case Jason.decode(str) do
        {:ok, _} -> true
        {:error, _} -> false
      end
    else
      false
    end
  end

  defp detect_nested_json(_), do: false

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

  # Prettify JSON content
  defp prettify_json(content) when is_binary(content) do
    try do
      # Try to decode and re-encode with pretty printing
      case Jason.decode(content) do
        {:ok, json} ->
          case Jason.encode(json, pretty: true) do
            {:ok, prettified} ->
              # Add syntax highlighting
              colorized = colorize_json(prettified, false)
              {:ok, colorized}

            {:error, _} ->
              :error
          end

        {:error, _} ->
          :error
      end
    rescue
      _ -> :error
    end
  end

  defp prettify_json(_), do: :error

  # Prettify JSON with nested JSON expansion
  defp prettify_json_with_nested(content, expand_nested \\ false)

  defp prettify_json_with_nested(content, expand_nested) when is_binary(content) do
    try do
      case Jason.decode(content) do
        {:ok, json} ->
          processed =
            if expand_nested do
              expand_nested_json(json)
            else
              prettify_nested_strings(json)
            end

          case Jason.encode(processed, pretty: true) do
            {:ok, prettified} ->
              colorized = colorize_json(prettified, expand_nested)
              {:ok, colorized}

            {:error, _} ->
              :error
          end

        {:error, _} ->
          :error
      end
    rescue
      _ -> :error
    end
  end

  defp prettify_json_with_nested(_, _), do: :error

  # Expand nested JSON strings into actual objects
  defp expand_nested_json(value) when is_binary(value) do
    if detect_nested_json(value) do
      case Jason.decode(value) do
        {:ok, json} -> expand_nested_json(json)
        {:error, _} -> value
      end
    else
      value
    end
  end

  defp expand_nested_json(value) when is_map(value) do
    Map.new(value, fn {k, v} -> {k, expand_nested_json(v)} end)
  end

  defp expand_nested_json(value) when is_list(value) do
    Enum.map(value, &expand_nested_json/1)
  end

  defp expand_nested_json(value), do: value

  # Prettify nested JSON strings
  defp prettify_nested_strings(value) when is_binary(value) do
    if detect_nested_json(value) do
      case Jason.decode(value) do
        {:ok, json} ->
          case Jason.encode(json, pretty: true) do
            {:ok, prettified} -> prettified
            {:error, _} -> value
          end

        {:error, _} ->
          value
      end
    else
      value
    end
  end

  defp prettify_nested_strings(value) when is_map(value) do
    Map.new(value, fn {k, v} -> {k, prettify_nested_strings(v)} end)
  end

  defp prettify_nested_strings(value) when is_list(value) do
    Enum.map(value, &prettify_nested_strings/1)
  end

  defp prettify_nested_strings(value), do: value

  # Colorize JSON for display
  defp colorize_json(json_string, _is_expanded) do
    json_string
    |> String.replace(
      ~r/"([^"]+)":/,
      ~s(<span class="text-blue-600 dark:text-blue-400">"\\1":</span>)
    )
    |> String.replace(
      ~r/: "([^"]*)"/,
      ~s(: <span class="text-green-600 dark:text-green-400">"\\1"</span>)
    )
    |> String.replace(
      ~r/: (\d+\.?\d*)/,
      ~s(: <span class="text-orange-600 dark:text-orange-400">\\1</span>)
    )
    |> String.replace(
      ~r/: (true|false)/,
      ~s(: <span class="text-purple-600 dark:text-purple-400">\\1</span>)
    )
    |> String.replace(
      ~r/: (null)/,
      ~s(: <span class="text-gray-500 dark:text-gray-400">\\1</span>)
    )
  end
end
