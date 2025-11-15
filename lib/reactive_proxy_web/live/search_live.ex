defmodule ReactiveProxyWeb.SearchLive do
  @moduledoc """
  LiveView for searching historical proxy requests and responses.
  """

  use ReactiveProxyWeb, :live_view
  require Logger
  alias ReactiveProxy.Settings
  alias ReactiveProxyWeb.JsonFormatter
  import ReactiveProxyWeb.NotificationHelpers

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  # Page size for pagination and stream limits
  @page_size 20

  @impl true
  def mount(params, _session, socket) do
    # Get current user and their tenant
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    # Use user-level timezone setting
    timezone = (current_user && current_user.timezone) || "UTC"
    mask_headers = Settings.get_mask_headers(tenant_id)
    mask_query_params = Settings.get_mask_query_params(tenant_id)

    # Load recording mode
    recording_mode =
      if tenant_id do
        Settings.get_recording_mode(tenant_id)
      else
        :record_all
      end

    # Initialize filters - load from URL params if present
    initial_filters = %{
      "all" => params["all"] || "",
      "id" => params["id"] || "",
      "methods" => params["methods"] || [],
      "status" => params["status"] || "",
      "protocol" => params["protocol"] || "",
      "client_protocol" => params["client_protocol"] || "",
      "url" => params["url"] || "",
      "query_params" => params["query_params"] || "",
      "headers" => params["headers"] || "",
      "body" => params["body"] || "",
      "response_time_min" => params["response_time_min"] || "",
      "response_time_max" => params["response_time_max"] || "",
      "request_body_size" => params["request_body_size"] || "",
      "response_body_size" => params["response_body_size"] || "",
      "row_limit" => params["row_limit"] || "100",
      "time_range" => params["time_range"] || "",
      "date_from" => params["date_from"] || "",
      "date_to" => params["date_to"] || ""
    }

    # Store all URL params (including non-search ones like tab from monitor)
    # Build current_uri from all params (preserving non-search params like tab)
    current_uri = build_uri_with_all_params("/search", params, initial_filters)

    # Check if we have active filters from URL params
    active_count = count_active_filters(initial_filters)
    has_filters = active_count > 0

    # Initialize assigns
    socket =
      socket
      |> assign(:page_title, "Search History")
      |> assign(:current_scope, socket.assigns[:current_user])
      |> assign(:current_user, current_user)
      |> assign(:current_tenant_id, tenant_id)
      |> assign(:current_tenant, current_tenant)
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
      |> assign(:per_page, @page_size)
      |> assign(:total_pages, 0)
      |> assign(:masking_enabled, true)
      |> assign(:mask_headers, mask_headers)
      |> assign(:mask_query_params, mask_query_params)
      |> assign(:recording_mode, recording_mode)
      |> stream(:http_exchanges, [], reset: true)

    # Defer data loading to after mount completes
    if connected?(socket) and has_filters do
      send(self(), :load_data)
    end

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Handle URL parameter changes from push_patch
    filters = load_filters_from_params(params, socket.assigns.filters)

    if filters != socket.assigns.filters do
      active_count = count_active_filters(filters)
      # Preserve all params including non-search ones like tab
      current_uri = build_uri_with_all_params("/search", params, filters)

      {:noreply,
       socket
       |> assign(:url_params, params)
       |> assign(:filters, filters)
       |> assign(:filter_form, to_form(filters))
       |> assign(:active_filter_count, active_count)
       |> assign(:current_uri, current_uri)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info(:load_data, socket) do
    {:noreply, load_and_filter_data(socket)}
  end

  @impl true
  def handle_event("search", _params, socket) do
    try do
      filters = socket.assigns.filters
      # Use url_params to preserve non-search params like tab
      path = build_uri_with_all_params("/search", socket.assigns.url_params, filters)

      socket =
        socket
        # Clear expanded rows and reset to page 1 on new search
        |> assign(:expanded_rows, MapSet.new())
        |> assign(:current_page, 1)
        |> assign(:current_uri, path)
        |> assign(:filter_form, to_form(filters))
        |> load_and_filter_data()
        |> push_patch(to: path, replace: true)

      {:noreply, socket}
    rescue
      e ->
        Logger.error("[Search] Error during search: #{inspect(e)}")
        Logger.error("[Search] Stacktrace: #{inspect(__STACKTRACE__)}")

        socket =
          socket
          |> notify_error("An error occurred during search. Please try again.")

        {:noreply, socket}
    end
  end

  def handle_event("update_filters", %{"filters" => filters}, socket) do
    # Normalize methods: if it's an empty string from hidden input, convert to empty list
    normalized_filters =
      case filters["methods"] do
        "" -> Map.put(filters, "methods", [])
        methods when is_binary(methods) -> Map.put(filters, "methods", [])
        _ -> filters
      end

    # Update filter count
    active_count = count_active_filters(normalized_filters)

    # Check if page size changed
    old_page_size = @page_size
    new_page_size = @page_size

    socket =
      socket
      |> assign(:filters, normalized_filters)
      |> assign(:filter_form, to_form(normalized_filters))
      |> assign(:active_filter_count, active_count)
      |> assign(
        :current_uri,
        build_uri_with_all_params("/search", socket.assigns.url_params, normalized_filters)
      )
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
      "id" => "",
      "methods" => [],
      "status" => "",
      "protocol" => "",
      "client_protocol" => "",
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

    # Preserve non-search params like tab when clearing filters
    path = build_uri_with_all_params("/search", socket.assigns.url_params, initial_filters)

    socket =
      socket
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:active_filter_count, 0)
      |> assign(:current_uri, path)
      |> push_patch(to: path, replace: true)

    {:noreply, socket}
  end

  def handle_event("client_expanded_row", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    updated_rows = MapSet.put(expanded_rows, row_id)

    socket =
      socket
      |> assign(:expanded_rows, updated_rows)
      |> maybe_fetch_row_details(row_id)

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

    # Update URL params with new time_range
    time_range = updated_filters["time_range"]

    updated_url_params =
      if time_range != "" and time_range != "custom" do
        Map.put(socket.assigns.url_params, "time_range", time_range)
      else
        Map.put(socket.assigns.url_params, "time_range", "")
      end

    current_uri = build_uri_with_all_params("/search", updated_url_params, updated_filters)

    socket =
      socket
      |> assign(:filters, updated_filters)
      |> assign(:filter_form, Phoenix.Component.to_form(%{"filters" => updated_filters}))
      |> assign(:url_params, updated_url_params)
      |> assign(:current_uri, current_uri)
      |> push_patch(to: current_uri)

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

    # Update the stream item with collapsed state
    socket =
      case get_exchange_from_db(row_id, socket) do
        {:ok, exchange} ->
          # Mark as collapsed
          socket
          |> stream_insert(:http_exchanges, Map.merge(exchange, %{id: row_id, expanded: false}),
            limit: @page_size
          )

        _ ->
          socket
      end

    {:noreply, assign(socket, :expanded_rows, updated_rows)}
  end

  def handle_event("prettify_body", params, socket) do
    # Handle both formats
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]
    record_type = params["record_type"] || params["record-type"]

    # Find the record to get the full content
    record = find_record_by_id_and_type(record_id, record_type, socket)

    case record do
      nil ->
        {:noreply, socket}

      _ ->
        # Get the displayable content
        case ReactiveProxy.DataMasker.get_displayable_body_content(
               record,
               socket.assigns.current_user.current_tenant_id,
               nil
             ) do
          {:ok, :text, content} ->
            # Try to prettify as JSON (syntax highlighting done client-side)
            case JsonFormatter.prettify_json(content) do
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

    # Find the record to get the full content
    record = find_record_by_id_and_type(record_id, record_type, socket)

    case record do
      nil ->
        {:noreply, socket}

      _ ->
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

  def handle_event("add_to_tests", %{"request-id" => request_id}, socket) do
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    # Load the exchange with all its data
    case ReactiveProxy.Proxy.HttpExchange
         |> Ash.get(request_id, actor: current_user, tenant: tenant_id) do
      {:ok, exchange} ->
        # Check if the exchange has a response (status_code present)
        if exchange.status_code do
          # Create test (defaulting to mock type) from exchange data
          test_params = %{
            tenant_id: tenant_id,
            name: "Test from #{exchange.method} #{exchange.url}",
            description: "Created from request #{exchange.id}",
            enabled: true,
            # Default to mock type
            type: :mock,
            priority: 100,
            method: exchange.method || "GET",
            url: exchange.url || "/",
            # Start with no conditions, user can add them later
            conditions: %{},
            request_headers: exchange.request_headers,
            query_params: exchange.query_params,
            request_text_body: exchange.request_text_body,
            request_binary_body: exchange.request_binary_body,
            request_body_file_path: exchange.request_body_file_path,
            request_content_type: exchange.request_content_type,
            request_body_size: exchange.request_body_size,
            request_storage_type: exchange.request_storage_type,
            request_is_truncated: exchange.request_is_truncated,
            status_code: exchange.status_code,
            response_headers: exchange.response_headers,
            response_text_body: exchange.response_text_body,
            response_binary_body: exchange.response_binary_body,
            response_body_file_path: exchange.response_body_file_path,
            response_content_type: exchange.response_content_type,
            response_body_size: exchange.response_body_size,
            response_storage_type: exchange.response_storage_type,
            response_is_truncated: exchange.response_is_truncated,
            response_time_ms: exchange.response_time_ms,
            # No delay by default
            response_delay_ms: 0,
            # Empty for mock type
            assertions: %{},
            client_ip: exchange.client_ip,
            user_agent: exchange.user_agent,
            created_from_request_id: exchange.id
          }

          case Ash.create(ReactiveProxy.Testing.Test, test_params,
                 actor: current_user,
                 tenant: tenant_id,
                 authorize?: true
               ) do
            {:ok, created_test} ->
              # Update the test to add a REACTIVE-PROXY-MOCK-ID header condition with the test's ID
              updated_conditions = %{
                "0" => %{
                  "type" => "header",
                  "field" => "REACTIVE-PROXY-MOCK-ID",
                  "operator" => "equals",
                  "value" => created_test.id
                }
              }

              case Ash.update(created_test, %{"conditions" => updated_conditions},
                     actor: current_user,
                     tenant: tenant_id,
                     authorize?: true
                   ) do
                {:ok, _updated_test} ->
                  socket = notify_success(socket, "Test created successfully (as mock)")
                  {:noreply, socket}

                {:error, update_error} ->
                  Logger.error(
                    "[SearchLive] Failed to update test conditions: #{inspect(update_error)}"
                  )

                  # Still created successfully, just without the condition
                  socket =
                    notify_success(socket, "Test created (without REACTIVE_MOCK_ID condition)")

                  {:noreply, socket}
              end

            {:error, error} ->
              Logger.error("[SearchLive] Failed to create test: #{inspect(error)}")
              socket = notify_error(socket, "Failed to create test")
              {:noreply, socket}
          end
        else
          socket = notify_error(socket, "No response available for this request")
          {:noreply, socket}
        end

      {:error, _} ->
        socket = notify_error(socket, "Request not found")
        {:noreply, socket}
    end
  end

  def handle_event("download_body", %{"record-id" => record_id, "type" => type}, socket) do
    # Find the record directly from database
    record = find_record_by_id_and_type(record_id, type, socket)

    case record do
      nil ->
        {:noreply, socket}

      %{storage_type: :file, body_file_path: file_path, content_type: content_type}
      when is_binary(file_path) ->
        # File-stored body - read from disk
        case File.read(file_path) do
          {:ok, content} ->
            # Use the actual filename from disk
            filename = Path.basename(file_path)

            socket =
              socket
              |> push_event("download", %{
                "content" => Base.encode64(content),
                "filename" => filename,
                "content_type" => content_type || "application/octet-stream"
              })

            {:noreply, socket}

          {:error, _reason} ->
            socket = notify_error(socket, "Failed to read body file from disk")
            {:noreply, socket}
        end

      %{storage_type: storage_type}
      when storage_type in [:inline_text, :inline_binary] ->
        # Inline content doesn't have download support in the UI
        socket = notify_error(socket, "Download not available for inline content")
        {:noreply, socket}

      _ ->
        socket = notify_error(socket, "Cannot download body content")
        {:noreply, socket}
    end
  end

  def handle_event("add_host_to_ignore", %{"url" => url}, socket) do
    # Extract host from URL
    host =
      case URI.parse(url) do
        %URI{host: nil} -> nil
        %URI{host: host} -> host
      end

    if host do
      current_user = socket.assigns[:current_user]
      current_tenant = socket.assigns[:current_tenant]

      if current_tenant do
        # Get tenant
        case ReactiveProxy.Accounts.Tenant.get_by_id(%{id: current_tenant.id},
               actor: current_user
             ) do
          {:ok, tenant} ->
            current_hosts = tenant.ignored_hosts || []

            # Check if host is already in the list
            if host in current_hosts do
              socket = notify_info(socket, "Host #{host} is already in the ignore list")
              {:noreply, socket}
            else
              # Add the new host to the ignore list
              updated_hosts = [host | current_hosts]

              case ReactiveProxy.Accounts.Tenant.update(tenant, %{ignored_hosts: updated_hosts},
                     actor: current_user
                   ) do
                {:ok, updated_tenant} ->
                  # Update the cache with the new tenant settings
                  Settings.update_tenant_settings(tenant.id, updated_tenant)

                  socket = notify_success(socket, "Added #{host} to ignore list")
                  {:noreply, socket}

                {:error, error} ->
                  Logger.error("Failed to update ignore list: #{inspect(error)}")
                  socket = notify_error(socket, "Failed to update ignore list")
                  {:noreply, socket}
              end
            end

          {:error, error} ->
            Logger.error("Failed to load tenant: #{inspect(error)}")
            socket = notify_error(socket, "Failed to load tenant settings")
            {:noreply, socket}
        end
      else
        socket = notify_error(socket, "No tenant associated with current user")
        {:noreply, socket}
      end
    else
      socket = notify_error(socket, "Unable to extract host from URL")
      {:noreply, socket}
    end
  end

  def handle_event("ignore_domain", %{"url" => url}, socket) do
    # Extract the top-level domain from the URL
    domain =
      case URI.parse(url) do
        %URI{host: nil} -> nil
        %URI{host: host} -> extract_top_domain(host)
      end

    if domain do
      current_user = socket.assigns[:current_user]
      current_tenant = socket.assigns[:current_tenant]

      if current_tenant do
        # Get tenant
        case ReactiveProxy.Accounts.Tenant.get_by_id(%{id: current_tenant.id},
               actor: current_user
             ) do
          {:ok, tenant} ->
            current_hosts = tenant.ignored_hosts || []

            # Check if domain is already in the list
            if domain in current_hosts do
              socket = notify_info(socket, "Domain #{domain} is already in the ignore list")
              {:noreply, socket}
            else
              # Add the new domain to the ignore list
              updated_hosts = [domain | current_hosts]

              case ReactiveProxy.Accounts.Tenant.update(tenant, %{ignored_hosts: updated_hosts},
                     actor: current_user
                   ) do
                {:ok, updated_tenant} ->
                  # Update the cache with the new tenant settings
                  Settings.update_tenant_settings(tenant.id, updated_tenant)

                  socket = notify_success(socket, "Added domain #{domain} to ignore list")
                  {:noreply, socket}

                {:error, error} ->
                  Logger.error("Failed to update ignore list: #{inspect(error)}")
                  socket = notify_error(socket, "Failed to update ignore list")
                  {:noreply, socket}
              end
            end

          {:error, error} ->
            Logger.error("Failed to load tenant: #{inspect(error)}")
            socket = notify_error(socket, "Failed to load tenant settings")
            {:noreply, socket}
        end
      else
        socket = notify_error(socket, "No tenant associated with current user")
        {:noreply, socket}
      end
    else
      socket = notify_error(socket, "Unable to extract domain from URL")
      {:noreply, socket}
    end
  end

  defp load_and_filter_data(socket) do
    # Get page size from row_limit filter
    per_page = @page_size

    # Calculate date range from filters
    date_range = calculate_date_range(socket.assigns.filters, socket.assigns.timezone)

    # Get current page offset
    current_page = socket.assigns.current_page
    offset = (current_page - 1) * per_page

    # Build query with all filters applied at database level
    query = build_filtered_query(socket.assigns.filters, date_range)

    # Get current tenant from socket
    current_tenant = socket.assigns[:current_tenant]
    current_user = socket.assigns[:current_user]
    # Get the tenant_id for Ash queries
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    # Get total count (without pagination)
    total_count =
      case Ash.count(query, actor: current_user, tenant: tenant_id, timeout: 30_000) do
        {:ok, count} ->
          count

        {:error, error} ->
          Logger.error("[Search] Failed to count results: #{inspect(error)}")
          0
      end

    # Get paginated results - need to load proxy_user relationship
    paginated_query =
      query
      |> Ash.Query.limit(per_page)
      |> Ash.Query.offset(offset)
      |> Ash.Query.load(:proxy_user)

    exchanges =
      case Ash.read(paginated_query, actor: current_user, tenant: tenant_id, timeout: 60_000) do
        {:ok, results} ->
          results
          |> Enum.map(fn exchange ->
            # Pass the exchange directly, just add proxy_user_name and expanded state
            exchange
            |> Map.put(:proxy_user_name, get_proxy_user_name(exchange))
            |> Map.put(:expanded, false)
          end)
          # Apply filters that can't be done in database
          |> apply_complex_filters(socket.assigns.filters)

        {:error, error} ->
          Logger.error("[Search] Failed to load requests: #{inspect(error)}")
          []
      end

    Logger.info(
      "[Search] Loaded #{length(exchanges)} exchanges for page #{current_page} (total: #{total_count})"
    )

    # Calculate pagination
    total_pages = max(1, div(total_count + per_page - 1, per_page))
    current_page = min(current_page, total_pages)

    socket
    |> stream(:http_exchanges, exchanges, reset: true)
    |> assign(:total_count, total_count)
    |> assign(:displayed_count, length(exchanges))
    |> assign(:current_page, current_page)
    |> assign(:total_pages, total_pages)
    |> assign(:per_page, per_page)
  end

  # Build a filtered query with all search filters applied at the database level
  defp build_filtered_query(filters, date_range) do
    import Ash.Query

    # Base fields always needed for display
    base_fields = [
      :id,
      :method,
      :url,
      :requested_at,
      :request_body_size,
      :request_storage_type,
      :request_is_truncated,
      :request_body_decompressed,
      :status_code,
      :response_time_ms,
      :responded_at,
      :response_body_size,
      :response_storage_type,
      :response_is_truncated,
      :response_body_decompressed,
      :retry_count,
      :rules_applied,
      :applied_rule_ids,
      :protocol_version,
      :client_protocol,
      :protocol_negotiated,
      :alpn_protocol,
      :http2_stream_id,
      :http2_multiplexed
    ]

    # Add fields needed for filtering
    fields =
      if needs_extra_fields_for_filters?(filters) do
        base_fields ++
          [
            :request_headers,
            :response_headers,
            :query_params,
            :request_text_body,
            :response_text_body
          ]
      else
        base_fields
      end

    query =
      ReactiveProxy.Proxy.HttpExchange
      |> apply_date_filter(date_range)
      |> sort(requested_at: :desc)
      |> select(fields)

    # Apply database-level filters where possible
    # Apply ID filter - supports partial UUID matching with OR (|) separator
    query =
      case filters["id"] do
        id_filter when is_binary(id_filter) and id_filter != "" ->
          # Split by | for OR search
          id_terms =
            id_filter
            |> String.split("|")
            |> Enum.map(&String.trim/1)
            |> Enum.reject(&(&1 == ""))

          if Enum.empty?(id_terms) do
            query
          else
            # Use Ash's or_where to search for any of the ID terms
            Enum.reduce(id_terms, query, fn term, acc_query ->
              # Use fragment to cast UUID to text for partial matching
              filter(acc_query, fragment("CAST(? AS TEXT) ILIKE ?", id, ^"%#{term}%"))
            end)
          end

        _ ->
          query
      end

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

    # Apply status filter - supports comma-separated exact status codes (e.g., "200,404,500")
    query =
      case filters["status"] do
        status when is_binary(status) and status != "" ->
          # Split by comma, trim, and parse as integers
          status_codes =
            status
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
            # Filter for status codes in the list
            filter(query, status_code in ^status_codes)
          end

        _ ->
          query
      end

    # Apply protocol (server) filter
    query =
      case filters["protocol"] do
        protocol when is_binary(protocol) and protocol != "" ->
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

        _ ->
          query
      end

    # Apply client protocol filter
    query =
      case filters["client_protocol"] do
        client_protocol when is_binary(client_protocol) and client_protocol != "" ->
          case client_protocol do
            "http1" ->
              filter(query, client_protocol in ["HTTP/1.0", "HTTP/1.1"])

            "http2" ->
              filter(query, client_protocol in ["HTTP/2", "HTTP/2.0"])

            "none" ->
              filter(query, is_nil(client_protocol) or client_protocol == "")

            _ ->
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
          # Filter directly on request_body_size field
          case operator do
            :gt -> filter(query, request_body_size > ^size)
            :lt -> filter(query, request_body_size < ^size)
            :eq -> filter(query, request_body_size == ^size)
            _ -> query
          end

        _ ->
          query
      end

    # Apply response body size filter
    query =
      case parse_body_size(filters["response_body_size"]) do
        {:ok, operator, size} ->
          # Filter directly on response_body_size field
          case operator do
            :gt -> filter(query, response_body_size > ^size)
            :lt -> filter(query, response_body_size < ^size)
            :eq -> filter(query, response_body_size == ^size)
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

  # Database-level filter for headers (JSON search)
  defp apply_headers_filter(query, nil), do: query
  defp apply_headers_filter(query, ""), do: query

  defp apply_headers_filter(query, search_str) do
    search_terms = parse_or_terms(search_str)

    # Search both request and response headers
    Enum.reduce(search_terms, query, fn term, acc_query ->
      pattern = "%#{String.downcase(term)}%"
      import Ash.Query
      # Search in both request_headers and response_headers fields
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

  # Database-level "all" filter using full-text search
  defp apply_all_filter(query, nil), do: query
  defp apply_all_filter(query, ""), do: query

  defp apply_all_filter(query, search_str) do
    # Parse search terms for OR logic
    search_terms = parse_or_terms(search_str)

    if search_terms != [] do
      import Ash.Query
      # Build a combined OR filter for all search terms
      Enum.reduce(search_terms, query, fn term, acc_query ->
        pattern = "%#{term}%"
        # Search across multiple fields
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

  # Now we only need minimal in-memory filtering for edge cases
  defp apply_complex_filters(exchanges, _filters) do
    # All filters are now handled at database level
    exchanges
  end

  # Check if any filter needs extra fields to be loaded
  defp needs_extra_fields_for_filters?(filters) do
    filters["headers"] not in [nil, ""] or
      filters["query_params"] not in [nil, ""] or
      filters["body"] not in [nil, ""] or
      filters["all"] not in [nil, ""]
  end

  defp get_proxy_user_name(exchange) do
    case exchange.proxy_user do
      %{display_name: display_name} when is_binary(display_name) -> display_name
      %{username: username} when is_binary(username) -> username
      _ -> "Unknown"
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
  # time_range is in minutes as an integer string
  defp calculate_relative_time(now, time_range) when is_binary(time_range) do
    case Integer.parse(time_range) do
      {minutes, ""} when minutes > 0 ->
        DateTime.add(now, -minutes * 60, :second)

      _ ->
        nil
    end
  end

  defp calculate_relative_time(_now, _time_range), do: nil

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
  defp find_record_by_id_and_type(record_id, type, socket) do
    # Get tenant from socket if provided, otherwise skip tenant filtering
    # This is used for body display which may not always have socket context
    current_tenant = if socket, do: socket.assigns[:current_tenant], else: nil
    tenant_id = if current_tenant, do: current_tenant.id, else: nil
    actor = if socket, do: socket.assigns[:current_user], else: :system

    opts =
      if tenant_id do
        [actor: actor, tenant: tenant_id]
      else
        [actor: :system, authorize?: false]
      end

    case ReactiveProxy.Proxy.HttpExchange |> Ash.get(record_id, opts) do
      {:ok, exchange} ->
        # Return the appropriate part based on type
        case type do
          "request" ->
            %{
              id: exchange.id,
              text_body: exchange.request_text_body,
              binary_body: exchange.request_binary_body,
              body_file_path: exchange.request_body_file_path,
              content_type: exchange.request_content_type,
              body_size: exchange.request_body_size,
              storage_type: exchange.request_storage_type,
              is_truncated: exchange.request_is_truncated
            }

          "response" ->
            %{
              id: exchange.id,
              text_body: exchange.response_text_body,
              binary_body: exchange.response_binary_body,
              body_file_path: exchange.response_body_file_path,
              content_type: exchange.response_content_type,
              body_size: exchange.response_body_size,
              storage_type: exchange.response_storage_type,
              is_truncated: exchange.response_is_truncated
            }

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  # Helper to get an exchange from the database
  defp get_exchange_from_db(exchange_id, socket) do
    current_user = socket.assigns[:current_user]
    current_tenant = socket.assigns[:current_tenant]
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    case Ash.get(ReactiveProxy.Proxy.HttpExchange, exchange_id,
           actor: current_user,
           tenant: tenant_id
         ) do
      {:ok, exchange} ->
        # Load the proxy_user relationship
        {:ok, exchange} = Ash.load(exchange, :proxy_user, actor: current_user, tenant: tenant_id)
        # Return the flat exchange structure directly
        {:ok, exchange}

      _ ->
        {:error, :not_found}
    end
  end

  # Helper function to fetch full details for an expanded row
  defp maybe_fetch_row_details(socket, exchange_id) do
    # Get tenant context from socket
    current_user = socket.assigns[:current_user]
    current_tenant = socket.assigns[:current_tenant]
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    # Fetch full details for the exchange with tenant context
    case ReactiveProxy.Proxy.HttpExchange
         |> Ash.get(exchange_id, actor: current_user, tenant: tenant_id) do
      {:ok, exchange} ->
        # Load proxy_user and all body fields explicitly
        case Ash.load(
               exchange,
               [
                 :proxy_user,
                 :request_text_body,
                 :request_binary_body,
                 :response_text_body,
                 :response_binary_body,
                 :request_headers,
                 :response_headers,
                 :query_params
               ],
               actor: current_user,
               tenant: tenant_id
             ) do
          {:ok, loaded_exchange} ->
            # Pass the exchange directly, just add expanded state and proxy_user_name
            detailed_exchange =
              loaded_exchange
              |> Map.put(:expanded, true)
              |> Map.put(:proxy_user_name, get_proxy_user_name(loaded_exchange))

            # Update the stream item with the detailed data
            socket
            |> stream_insert(:http_exchanges, detailed_exchange, limit: @page_size)

          {:error, _} ->
            socket
        end

      {:error, _} ->
        socket
    end
  end

  # Load filters from URL params
  defp load_filters_from_params(params, default_filters) do
    # Normalize methods - could be from URL as "methods[]" or from form as "methods"
    methods =
      cond do
        # From URL query string: methods[]=POST&methods[]=GET
        params["methods[]"] && is_list(params["methods[]"]) ->
          params["methods[]"]

        # From form or already normalized
        params["methods"] && is_list(params["methods"]) ->
          params["methods"]

        # Comma-separated string (shouldn't happen but handle it)
        is_binary(params["methods"]) && params["methods"] != "" ->
          String.split(params["methods"], ",")

        # Default
        true ->
          default_filters["methods"] || []
      end

    %{
      "all" => params["all"] || default_filters["all"] || "",
      "id" => params["id"] || default_filters["id"] || "",
      "methods" => methods,
      "status" => params["status"] || default_filters["status"] || "",
      "protocol" => params["protocol"] || default_filters["protocol"] || "",
      "client_protocol" => params["client_protocol"] || default_filters["client_protocol"] || "",
      "url" => params["url"] || default_filters["url"] || "",
      "query_params" => params["query_params"] || default_filters["query_params"] || "",
      "headers" => params["headers"] || default_filters["headers"] || "",
      "body" => params["body"] || default_filters["body"] || "",
      "response_time_min" =>
        params["response_time_min"] || default_filters["response_time_min"] || "",
      "response_time_max" =>
        params["response_time_max"] || default_filters["response_time_max"] || "",
      "request_body_size" =>
        params["request_body_size"] || default_filters["request_body_size"] || "",
      "response_body_size" =>
        params["response_body_size"] || default_filters["response_body_size"] || "",
      "row_limit" => params["row_limit"] || default_filters["row_limit"] || "100",
      "time_range" => params["time_range"] || default_filters["time_range"] || "",
      "date_from" => params["date_from"] || default_filters["date_from"] || "",
      "date_to" => params["date_to"] || default_filters["date_to"] || ""
    }
  end

  # Build URI preserving all params from URL (including non-search params like tab)
  defp build_uri_with_all_params(path, all_params, page_filters) do
    # Start with all params from URL
    # Then override with page-specific filter values
    combined_params = Map.merge(all_params, page_filters)

    # Filter out empty values and convert to query string
    query_parts =
      combined_params
      |> Enum.filter(fn
        {_key, list} when is_list(list) -> length(list) > 0
        {"row_limit", "100"} -> false
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.flat_map(fn
        # Convert list values to multiple key-value pairs (e.g., methods[]=POST&methods[]=GET)
        {key, list} when is_list(list) ->
          Enum.map(list, fn value -> {key <> "[]", value} end)

        # Keep regular key-value pairs as-is
        {key, value} ->
          [{key, value}]
      end)

    if length(query_parts) > 0 do
      path <> "?" <> URI.encode_query(query_parts)
    else
      path
    end
  end

  # Extract top-level domain from host
  defp extract_top_domain(host) when is_binary(host) do
    parts = String.split(host, ".")

    case length(parts) do
      # Single part (e.g., "localhost")
      1 ->
        host

      # Two parts (e.g., "example.com")
      2 ->
        host

      # Three or more parts - take last two for most cases
      _ ->
        # Handle special cases like co.uk, com.au, etc.
        if Enum.at(parts, -2) in ["co", "com", "net", "org", "edu", "gov"] and
             Enum.at(parts, -1) in ["uk", "au", "jp", "nz", "za", "in", "br"] do
          # Special second-level domain (e.g., "example.co.uk")
          Enum.slice(parts, -3, 3) |> Enum.join(".")
        else
          # Standard domain (e.g., "subdomain.example.com" -> "example.com")
          Enum.slice(parts, -2, 2) |> Enum.join(".")
        end
    end
  end
end
