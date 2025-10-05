defmodule ReactiveProxyWeb.MocksLive do
  @moduledoc """
  LiveView for managing mock responses.
  """

  use ReactiveProxyWeb, :live_view
  require Logger
  import ReactiveProxyWeb.Components.MockDetailsComponents
  alias ReactiveProxyWeb.Components.JsonFormatter
  import ReactiveProxyWeb.NotificationHelpers

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(params, _session, socket) do
    Logger.info("[Mocks] Mounting MocksLive")

    # Load settings for timezone and masking
    settings = get_settings()
    timezone = get_timezone(settings)
    mask_headers = Map.get(settings, :mask_headers, [])
    mask_query_params = Map.get(settings, :mask_query_params, [])

    # Initialize filters - load from URL params if present
    initial_filters = %{
      "all" => params["all"] || "",
      "methods" => params["methods"] || [],
      "url" => params["url"] || "",
      "enabled" => params["enabled"] || "all",
      "name" => params["name"] || "",
      "row_limit" => params["row_limit"] || "100"
    }

    # Build current_uri from params, preserving all URL params
    current_uri = build_uri_with_all_params("/mocks", params, initial_filters)

    # Check if we have active filters from URL params
    active_count = count_active_filters(initial_filters)

    socket =
      socket
      |> assign(:page_title, "Mock Management")
      |> assign(:current_scope, socket.assigns[:current_user])
      |> assign(:url_params, params)
      |> assign(:current_uri, current_uri)
      |> assign(:total_count, 0)
      |> assign(:displayed_count, 0)
      |> assign(:timezone, timezone)
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:active_filter_count, active_count)
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:current_page, 1)
      |> assign(:per_page, get_row_limit(initial_filters))
      |> assign(:total_pages, 0)
      |> assign(:masking_enabled, true)
      |> assign(:mask_headers, mask_headers)
      |> assign(:mask_query_params, mask_query_params)
      |> stream(:mocks, [], reset: true)
      |> load_mocks()

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Handle URL parameter changes from push_patch
    filters = load_filters_from_params(params, socket.assigns.filters)

    if filters != socket.assigns.filters do
      active_count = count_active_filters(filters)
      current_uri = build_uri_with_all_params("/mocks", params, filters)

      {:noreply,
       socket
       |> assign(:url_params, params)
       |> assign(:filters, filters)
       |> assign(:filter_form, to_form(filters))
       |> assign(:active_filter_count, active_count)
       |> assign(:current_uri, current_uri)}
    else
      {:noreply, assign(socket, :url_params, params)}
    end
  end

  @impl true
  def handle_event("search", _params, socket) do
    Logger.info("[Mocks] Performing search with filters: #{inspect(socket.assigns.filters)}")

    filters = socket.assigns.filters
    path = build_uri_with_all_params("/mocks", socket.assigns.url_params, filters)

    socket =
      socket
      |> assign(:current_page, 1)
      |> assign(:current_uri, path)
      |> load_mocks()
      |> push_patch(to: path, replace: true)

    {:noreply, socket}
  end

  def handle_event("update_filters", %{"filters" => filters}, socket) do
    Logger.info("[Mocks] Updating filters")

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
      |> assign(:current_uri, build_uri_with_all_params("/mocks", socket.assigns.url_params, filters))
      |> then(fn s ->
        # Update page size if it changed
        if old_page_size != new_page_size do
          s |> assign(:per_page, new_page_size)
        else
          s
        end
      end)

    {:noreply, socket}
  end

  def handle_event("clear_filters", _params, socket) do
    initial_filters = %{
      "all" => "",
      "methods" => [],
      "url" => "",
      "enabled" => "all",
      "name" => "",
      "row_limit" => "100"
    }

    path = build_uri_with_all_params("/mocks", socket.assigns.url_params, initial_filters)

    socket =
      socket
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:active_filter_count, 0)
      |> assign(:current_uri, path)
      |> push_patch(to: path, replace: true)

    {:noreply, socket}
  end

  def handle_event("toggle_enabled", %{"mock-id" => mock_id}, socket) do
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    case ReactiveProxy.Proxy.Mock |> Ash.get(mock_id, actor: current_user, tenant: tenant_id) do
      {:ok, mock} ->
        case ReactiveProxy.Proxy.Mock.update(mock, %{enabled: !mock.enabled},
               actor: current_user,
               tenant: tenant_id
             ) do
          {:ok, _updated_mock} ->
            socket =
              socket
              |> notify_success("Mock #{if(!mock.enabled, do: "enabled", else: "disabled")}")
              |> load_mocks()

            {:noreply, socket}

          {:error, _reason} ->
            socket = notify_error(socket, "Failed to update mock")
            {:noreply, socket}
        end

      {:error, _reason} ->
        socket = notify_error(socket, "Mock not found")
        {:noreply, socket}
    end
  end

  def handle_event("delete_mock", %{"mock-id" => mock_id}, socket) do
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    case ReactiveProxy.Proxy.Mock |> Ash.get(mock_id, actor: current_user, tenant: tenant_id) do
      {:ok, mock} ->
        case ReactiveProxy.Proxy.Mock.destroy(mock, actor: current_user, tenant: tenant_id) do
          :ok ->
            socket =
              socket
              |> notify_success("Mock deleted successfully")
              |> load_mocks()

            {:noreply, socket}

          {:error, _reason} ->
            socket = notify_error(socket, "Failed to delete mock")
            {:noreply, socket}
        end

      {:error, _reason} ->
        socket = notify_error(socket, "Mock not found")
        {:noreply, socket}
    end
  end

  def handle_event("edit_mock", %{"mock-id" => _mock_id}, socket) do
    # TODO: Implement edit modal or navigation to edit page
    socket = notify_info(socket, "Edit functionality coming soon")
    {:noreply, socket}
  end

  def handle_event("next_page", _params, socket) do
    new_page = min(socket.assigns.current_page + 1, socket.assigns.total_pages)

    socket =
      socket
      |> assign(:current_page, new_page)
      |> load_mocks()

    {:noreply, socket}
  end

  def handle_event("prev_page", _params, socket) do
    new_page = max(socket.assigns.current_page - 1, 1)

    socket =
      socket
      |> assign(:current_page, new_page)
      |> load_mocks()

    {:noreply, socket}
  end

  def handle_event("goto_page", %{"page" => page_str}, socket) do
    case Integer.parse(page_str) do
      {page, _} ->
        new_page = page |> max(1) |> min(socket.assigns.total_pages)

        socket =
          socket
          |> assign(:current_page, new_page)
          |> load_mocks()

        {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("client_expanded_row", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    updated_rows = MapSet.put(expanded_rows, row_id)

    {:noreply, assign(socket, :expanded_rows, updated_rows)}
  end

  def handle_event("client_collapsed_row", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    updated_rows = MapSet.delete(expanded_rows, row_id)

    {:noreply, assign(socket, :expanded_rows, updated_rows)}
  end

  def handle_event("prettify_body", params, socket) do
    # Handle both formats
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]
    record_type = params["record_type"] || params["record-type"]

    # For mocks, we need to extract the mock ID from the record_id
    # record_id format is "mock-request-{mock_id}" or "mock-response-{mock_id}"
    mock_id =
      case String.split(record_id, "-", parts: 3) do
        ["mock", _type, id] -> id
        _ -> nil
      end

    # Find the mock
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    mock =
      if mock_id do
        case Ash.get(ReactiveProxy.Proxy.Mock, mock_id, actor: current_user, tenant: tenant_id) do
          {:ok, mock} -> mock
          _ -> nil
        end
      else
        nil
      end

    case mock do
      nil ->
        {:noreply, socket}

      _ ->
        # Build a record structure for the DataMasker
        record = build_record_for_body(mock, record_type)

        # Get the displayable content
        case ReactiveProxy.DataMasker.get_displayable_body_content(
               record,
               socket.assigns.current_user.current_tenant_id,
               nil
             ) do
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

  def handle_event("show_raw_body", params, socket) do
    # Handle both old hyphenated and new underscore formats
    body_id = params["body_id"] || params["body-id"]

    # Simply push event to restore raw content
    socket =
      push_event(socket, "update_body_display", %{
        "body_id" => body_id,
        "is_prettified" => false
      })

    {:noreply, socket}
  end

  def handle_event("expand_nested_json", params, socket) do
    # Handle both formats
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]
    record_type = params["record_type"] || params["record-type"]

    # For mocks, we need to extract the mock ID from the record_id
    mock_id =
      case String.split(record_id, "-", parts: 3) do
        ["mock", _type, id] -> id
        _ -> nil
      end

    # Find the mock
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    mock =
      if mock_id do
        case Ash.get(ReactiveProxy.Proxy.Mock, mock_id, actor: current_user, tenant: tenant_id) do
          {:ok, mock} -> mock
          _ -> nil
        end
      else
        nil
      end

    case mock do
      nil ->
        {:noreply, socket}

      _ ->
        # Build a record structure for the DataMasker
        record = build_record_for_body(mock, record_type)

        # Get the displayable content
        case ReactiveProxy.DataMasker.get_displayable_body_content(
               record,
               socket.assigns.current_user.current_tenant_id,
               nil
             ) do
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
                socket = notify_error(socket, "Failed to expand nested JSON")
                {:noreply, socket}
            end

          _ ->
            {:noreply, socket}
        end
    end
  end

  def handle_event("collapse_nested_json", params, socket) do
    # Handle both old hyphenated and new underscore formats
    body_id = params["body_id"] || params["body-id"]

    # Push event to collapse back to prettified state
    socket =
      push_event(socket, "update_body_display", %{
        "body_id" => body_id,
        "is_collapsed" => true
      })

    {:noreply, socket}
  end

  def handle_event("download_body", params, socket) do
    _body_id = params["body-id"]
    record_id = params["record-id"]
    type = params["record-type"]

    # For mocks, we need to extract the mock ID from the record_id
    mock_id =
      case String.split(record_id, "-", parts: 3) do
        ["mock", _type, id] -> id
        _ -> nil
      end

    # Find the mock
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    mock =
      if mock_id do
        case Ash.get(ReactiveProxy.Proxy.Mock, mock_id, actor: current_user, tenant: tenant_id) do
          {:ok, mock} -> mock
          _ -> nil
        end
      else
        nil
      end

    case mock do
      nil ->
        {:noreply, socket}

      _ ->
        # Build a record structure for the BodyStorage
        record = build_record_for_body(mock, type)

        # Retrieve the body content
        case ReactiveProxy.BodyStorage.retrieve_body(record) do
          {:ok, body_content} ->
            # Generate filename
            filename = generate_download_filename(mock, type)

            # Push event to trigger download
            socket =
              push_event(socket, "download_file", %{
                "content" => Base.encode64(body_content),
                "filename" => filename,
                "mimetype" => "application/octet-stream"
              })

            {:noreply, socket}

          {:error, _reason} ->
            socket = notify_error(socket, "Failed to retrieve body for download")
            {:noreply, socket}
        end
    end
  end

  defp load_mocks(socket) do
    import Ash.Query

    # Get tenant context
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    # Get page size from row_limit filter
    per_page = get_row_limit(socket.assigns.filters)

    # Get current page offset
    current_page = socket.assigns.current_page
    offset = (current_page - 1) * per_page

    # Build query with filters
    query =
      ReactiveProxy.Proxy.Mock
      |> sort(inserted_at: :desc)

    # Apply filters
    query =
      query
      |> apply_method_filter(socket.assigns.filters["methods"])
      |> apply_url_filter(socket.assigns.filters["url"])
      |> apply_enabled_filter(socket.assigns.filters["enabled"])
      |> apply_name_filter(socket.assigns.filters["name"])
      |> apply_all_filter(socket.assigns.filters["all"])

    # Get total count
    total_count =
      case Ash.count(query, actor: current_user, tenant: tenant_id) do
        {:ok, count} -> count
        {:error, _} -> 0
      end

    # Get paginated results
    paginated_query =
      query
      |> limit(per_page)
      |> offset(offset)

    mocks =
      case Ash.read(paginated_query, actor: current_user, tenant: tenant_id) do
        {:ok, results} -> results
        {:error, _} -> []
      end

    # Calculate pagination
    total_pages = max(1, div(total_count + per_page - 1, per_page))
    current_page = min(current_page, total_pages)

    socket
    |> stream(:mocks, mocks, reset: true)
    |> assign(:total_count, total_count)
    |> assign(:displayed_count, length(mocks))
    |> assign(:current_page, current_page)
    |> assign(:total_pages, total_pages)
    |> assign(:per_page, per_page)
  end

  defp apply_method_filter(query, nil), do: query
  defp apply_method_filter(query, []), do: query

  defp apply_method_filter(query, methods) do
    import Ash.Query
    filter(query, method in ^methods)
  end

  defp apply_url_filter(query, nil), do: query
  defp apply_url_filter(query, ""), do: query

  defp apply_url_filter(query, url) do
    import Ash.Query
    filter(query, ilike(url, ^"%#{url}%"))
  end

  defp apply_enabled_filter(query, "all"), do: query

  defp apply_enabled_filter(query, "enabled") do
    import Ash.Query
    filter(query, enabled == true)
  end

  defp apply_enabled_filter(query, "disabled") do
    import Ash.Query
    filter(query, enabled == false)
  end

  defp apply_enabled_filter(query, _), do: query

  defp apply_name_filter(query, nil), do: query
  defp apply_name_filter(query, ""), do: query

  defp apply_name_filter(query, name) do
    import Ash.Query
    filter(query, ilike(name, ^"%#{name}%") or ilike(description, ^"%#{name}%"))
  end

  defp apply_all_filter(query, nil), do: query
  defp apply_all_filter(query, ""), do: query

  defp apply_all_filter(query, search_str) do
    import Ash.Query
    pattern = "%#{search_str}%"

    filter(
      query,
      ilike(name, ^pattern) or
        ilike(description, ^pattern) or
        ilike(url, ^pattern) or
        ilike(method, ^pattern)
    )
  end

  defp get_row_limit(filters) do
    case Integer.parse(filters["row_limit"] || "100") do
      {limit, _} when limit in [20, 50, 100, 200, 500] -> limit
      {limit, _} when limit > 0 and limit <= 1000 -> limit
      _ -> 100
    end
  end

  defp count_active_filters(filters) do
    filters
    |> Enum.count(fn
      {"methods", methods} -> methods != nil and methods != []
      {"row_limit", _} -> false
      {"enabled", "all"} -> false
      {_, value} -> value != nil and value != ""
    end)
  end

  defp get_settings do
    # Settings don't have multitenancy, so we can use system actor
    case ReactiveProxy.Proxy.Settings.read(actor: :system, authorize?: false) do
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

  # Pagination helper to generate page links
  defp pagination_links(_current_page, total_pages) when total_pages <= 7 do
    1..total_pages |> Enum.to_list()
  end

  defp pagination_links(current_page, total_pages) do
    # Show first page, last page, current page, and 2 pages on each side
    pages = [1]

    pages =
      if current_page > 4 do
        pages ++ ["..."]
      else
        pages
      end

    start_page = max(2, current_page - 2)
    end_page = min(total_pages - 1, current_page + 2)

    pages = pages ++ (start_page..end_page |> Enum.to_list())

    pages =
      if current_page < total_pages - 3 do
        pages ++ ["..."]
      else
        pages
      end

    if total_pages > 1 do
      pages ++ [total_pages]
    else
      pages
    end
  end

  # Helper function to build a record structure for body operations
  defp build_record_for_body(mock, "request") do
    %{
      __struct__: ReactiveProxy.Proxy.ProxyRequest,
      id: "mock-request-#{mock.id}",
      text_body: mock.request_text_body,
      binary_body: mock.request_binary_body,
      body_file_path: mock.request_body_file_path,
      content_type: mock.request_content_type,
      body_size: mock.request_body_size,
      storage_type: mock.request_storage_type,
      is_truncated: mock.request_is_truncated || false
    }
  end

  defp build_record_for_body(mock, "response") do
    %{
      __struct__: ReactiveProxy.Proxy.ProxyResponse,
      id: "mock-response-#{mock.id}",
      text_body: mock.response_text_body,
      binary_body: mock.response_binary_body,
      body_file_path: mock.response_body_file_path,
      content_type: mock.response_content_type,
      body_size: mock.response_body_size,
      storage_type: mock.response_storage_type,
      is_truncated: mock.response_is_truncated || false
    }
  end

  defp build_record_for_body(mock, type) when type in ["mock-request", "mock-response"] do
    # Handle type with prefix already
    actual_type = String.replace(type, "mock-", "")
    build_record_for_body(mock, actual_type)
  end

  # Generate download filename for mock body
  defp generate_download_filename(mock, type) do
    timestamp = DateTime.utc_now() |> DateTime.to_unix()

    # Import the helper functions from BodyStorage
    alias ReactiveProxy.BodyStorage

    # Get URL pattern from mock
    url = Map.get(mock, :url_pattern)

    # Extract endpoint name from URL pattern
    endpoint = if url, do: BodyStorage.extract_endpoint_from_url(url), else: "unknown"

    # Get file extension based on content type - mocks have response_content_type
    content_type = Map.get(mock, :response_content_type, "application/octet-stream")
    extension = BodyStorage.content_type_to_extension(content_type)

    # Format: mock_<type>_<endpoint>_<timestamp>.<extension>
    "mock_#{type}_#{endpoint}_#{timestamp}#{extension}"
  end

  # Load filters from URL params
  defp load_filters_from_params(params, default_filters) do
    %{
      "all" => params["all"] || default_filters["all"] || "",
      "methods" => params["methods"] || default_filters["methods"] || [],
      "url" => params["url"] || default_filters["url"] || "",
      "enabled" => params["enabled"] || default_filters["enabled"] || "all",
      "name" => params["name"] || default_filters["name"] || "",
      "row_limit" => params["row_limit"] || default_filters["row_limit"] || "100"
    }
  end

  # Build current URI for navbar link preservation
  defp build_mocks_uri(filters) do
    # Filter out empty values and defaults
    url_params =
      filters
      |> Enum.filter(fn
        # Skip empty lists (methods or any other list fields)
        {_key, list} when is_list(list) -> length(list) > 0
        {"enabled", "all"} -> false
        {"row_limit", "100"} -> false
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.into(%{})

    if map_size(url_params) > 0 do
      "/mocks?" <> URI.encode_query(url_params)
    else
      "/mocks"
    end
  end

  # Build URI with all params preserved (including non-mocks params like "tab" from monitor)
  defp build_uri_with_all_params(path, all_params, page_filters) do
    # Start with all params from URL
    # Then override with page-specific filter values
    combined_params = Map.merge(all_params, page_filters)

    # Filter out empty values
    url_params =
      combined_params
      |> Enum.filter(fn
        {_key, list} when is_list(list) -> length(list) > 0
        {"enabled", "all"} -> false
        {"row_limit", "100"} -> false
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.into(%{})

    if map_size(url_params) > 0 do
      path <> "?" <> URI.encode_query(url_params)
    else
      path
    end
  end
end
