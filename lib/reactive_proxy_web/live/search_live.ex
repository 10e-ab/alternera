defmodule ReactiveProxyWeb.SearchLive do
  @moduledoc """
  LiveView for searching historical proxy requests and responses.
  """

  use ReactiveProxyWeb, :live_view
  require Logger
  require Ash.Query
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Search.{QueryBuilder, QueryEncoder, QueryHelper, SavedSearch, Timeline}
  alias ReactiveProxyWeb.JsonFormatter
  import ReactiveProxyWeb.NotificationHelpers
  import ReactiveProxyWeb.Components.AdvancedSearch
  import ReactiveProxyWeb.Components.TimelineChart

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
      "time_range" => params["time_range"] || "5",
      "date_from" => params["date_from"] || "",
      "date_to" => params["date_to"] || ""
    }

    # Store all URL params (including non-search ones like tab from monitor)
    # Build current_uri from all params (preserving non-search params like tab)
    current_uri = build_uri_with_all_params("/search", params, initial_filters)

    # Check if we have active filters from URL params
    active_count = count_active_filters(initial_filters)
    has_filters = active_count > 0

    # Determine search mode from params (simple or advanced)
    search_mode = Map.get(params, "search_tab", "simple")

    # Load or initialize advanced query structure
    query_structure =
      case params["advanced_query"] do
        nil ->
          QueryHelper.default_query()

        encoded ->
          case QueryEncoder.decode(encoded) do
            {:ok, query} -> query
            _ -> QueryHelper.default_query()
          end
      end

    # Load saved searches for this tenant and user
    saved_searches = load_saved_searches(tenant_id, socket.assigns.current_user.id)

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
      |> assign(:search_mode, search_mode)
      |> assign(:query_structure, query_structure)
      |> assign(:query_modified, false)
      |> assign(:simple_search_collapsed, false)
      |> assign(:advanced_search_collapsed, false)
      |> assign(:saved_searches, saved_searches)
      |> assign(:current_saved_search, nil)
      |> assign(:show_save_dialog, false)
      |> assign(:show_load_dialog, false)
      |> assign(:save_form, to_form(%{"name" => "", "description" => "", "shared" => "false"}))
      |> assign(:search_shared, false)
      |> assign(:show_test_details, false)
      # Timeline assigns
      |> assign(:timeline_collapsed, params["timeline_collapsed"] == "true")
      |> assign(:timeline_loading, false)
      |> assign(:timeline_has_data, false)
      |> assign(:timeline_total_count, 0)
      |> assign(:timeline_resolution, nil)
      |> assign(:timeline_bucket_duration, 60)
      |> assign(:timeline_buckets, [])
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

    # Check for search mode change
    new_search_mode = Map.get(params, "search_tab", "simple")
    search_mode_changed = new_search_mode != socket.assigns.search_mode

    # Check for timeline collapsed state change
    new_timeline_collapsed = params["timeline_collapsed"] == "true"
    timeline_collapsed_changed = new_timeline_collapsed != socket.assigns.timeline_collapsed

    # Update timeline collapsed state if changed
    socket =
      if timeline_collapsed_changed do
        assign(socket, :timeline_collapsed, new_timeline_collapsed)
      else
        socket
      end

    # Load or update advanced query structure from URL
    new_query_structure =
      case params["advanced_query"] do
        nil ->
          socket.assigns.query_structure

        encoded ->
          case QueryEncoder.decode(encoded) do
            {:ok, query} -> query
            _ -> socket.assigns.query_structure
          end
      end

    query_structure_changed = new_query_structure != socket.assigns.query_structure
    filters_changed = filters != socket.assigns.filters

    timestamp_changed =
      Map.get(socket.assigns, :search_timestamp) !=
        Map.get(socket.assigns, :last_search_timestamp)

    # In advanced mode, always reload if timestamp changed (Search button clicked)
    # This ensures errors show up even if query hasn't changed
    should_reload =
      filters_changed || search_mode_changed || query_structure_changed ||
        (new_search_mode == "advanced" && timestamp_changed)

    if should_reload do
      active_count = count_active_filters(filters)
      # Preserve all params including non-search ones like tab
      current_uri = build_uri_with_all_params("/search", params, filters)

      socket =
        socket
        |> assign(:url_params, params)
        |> assign(:filters, filters)
        |> assign(:filter_form, to_form(filters))
        |> assign(:active_filter_count, active_count)
        |> assign(:current_uri, current_uri)
        |> assign(:search_mode, new_search_mode)
        |> assign(:query_structure, new_query_structure)
        |> assign(:last_search_timestamp, Map.get(socket.assigns, :search_timestamp))

      # Trigger data load if connected
      socket =
        if connected?(socket) do
          load_and_filter_data(socket)
        else
          socket
        end

      {:noreply, socket}
    else
      # Even if we don't reload, update current_uri if query structure changed
      socket =
        if query_structure_changed do
          current_uri = build_uri_with_all_params("/search", params, filters)

          socket
          |> assign(:url_params, params)
          |> assign(:current_uri, current_uri)
          |> assign(:query_structure, new_query_structure)
        else
          socket
        end

      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("search", _params, socket) do
    try do
      Logger.info("[Search] Search triggered, mode: #{socket.assigns.search_mode}")

      filters = socket.assigns.filters
      # Use url_params to preserve non-search params like tab and search_tab
      url_params = Map.put(socket.assigns.url_params, "search_tab", socket.assigns.search_mode)
      path = build_uri_with_all_params("/search", url_params, filters)

      socket =
        socket
        # Clear expanded rows and reset to page 1 on new search
        |> assign(:expanded_rows, MapSet.new())
        |> assign(:current_page, 1)
        |> assign(:current_uri, path)
        |> assign(:filter_form, to_form(filters))
        |> load_and_filter_data()
        |> push_patch(to: path, replace: true)

      Logger.info("[Search] Search completed, displayed: #{socket.assigns.displayed_count}")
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
      "time_range" => "5",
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

    # Just update the filters without triggering a search
    # The search will be triggered when the user clicks the Search button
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

  # Handle create_mock - creates a test with type :mock
  def handle_event("create_mock", %{"request_id" => request_id}, socket) do
    handle_create_test_from_exchange(request_id, :mock, socket)
  end

  # Handle create_assertion - creates a test with type :assert
  def handle_event("create_assertion", %{"request_id" => request_id}, socket) do
    handle_create_test_from_exchange(request_id, :assert, socket)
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

  # Advanced Search Event Handlers

  def handle_event("toggle_search_mode", _, socket) do
    new_mode = if socket.assigns.search_mode == "simple", do: "advanced", else: "simple"
    socket = assign(socket, :search_mode, new_mode)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("add_condition", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.add_condition(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("remove_condition", %{"path" => path, "index" => index_str}, socket) do
    query = socket.assigns.query_structure
    index = String.to_integer(index_str)
    updated_query = QueryHelper.remove_condition(query, path, index)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("update_condition_field", params, socket) do
    path = params["path"]
    index_str = params["index"]
    field = params["field"] || ""

    query = socket.assigns.query_structure
    index = String.to_integer(index_str)
    updated_query = QueryHelper.update_condition_field(query, path, index, field)

    Logger.debug("[Search] Updated query structure after field change: #{inspect(updated_query)}")

    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("update_condition_operator", params, socket) do
    path = params["path"]
    index_str = params["index"]
    operator = params["operator"] || ""

    query = socket.assigns.query_structure
    index = String.to_integer(index_str)
    updated_query = QueryHelper.update_condition_operator(query, path, index, operator)

    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("update_condition_value", params, socket) do
    path = params["path"]
    index_str = params["index"]

    # Determine the value based on whether we have key/value_field or single value
    value =
      cond do
        # Two-field input (key + value) for headers/query_params with eq/not_eq
        Map.has_key?(params, "key") or Map.has_key?(params, "value_field") ->
          key = params["key"] || ""
          val = params["value_field"] || ""

          # Only create map if at least one field has a value
          if key != "" or val != "" do
            %{"key" => key, "value" => val}
          else
            ""
          end

        # Multi-select (comes as list)
        is_list(params["value"]) ->
          Enum.join(params["value"], ",")

        # Single value
        is_binary(params["value"]) ->
          params["value"]

        true ->
          ""
      end

    query = socket.assigns.query_structure
    index = String.to_integer(index_str)
    updated_query = QueryHelper.update_condition_value(query, path, index, value)

    Logger.debug("[Search] Updated query structure after value change: #{inspect(updated_query)}")

    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("toggle_combinator", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_combinator(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("toggle_group_not", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_group_not(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("toggle_condition_enabled", %{"path" => path, "index" => index_str}, socket) do
    index = String.to_integer(index_str)
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_condition_enabled(query, path, index)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("toggle_group_enabled", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_group_enabled(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("add_group", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.add_group(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("remove_group", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.remove_group(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("clear_advanced_query", _, socket) do
    socket = assign_query_structure(socket, QueryHelper.default_query())
    path = build_search_url(socket)
    socket = assign(socket, :current_uri, path)
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event(
        "reorder_condition",
        %{"path" => path, "from_index" => from_idx, "to_index" => to_idx},
        socket
      ) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.reorder_condition(query, path, from_idx, to_idx)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event(
        "move_condition",
        %{
          "from_path" => from_path,
          "to_path" => to_path,
          "from_index" => from_idx,
          "to_index" => to_idx
        },
        socket
      ) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.move_condition(query, from_path, to_path, from_idx, to_idx)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event(
        "add_filter",
        %{"field" => field, "filter-value" => filter_value, "operator" => operator} = params,
        socket
      ) do
    require Logger

    # Check if we have a key parameter for headers/query_params
    filter_key = Map.get(params, "filter-key", "")

    # Build the value - use map for headers/query_params with eq/not_eq when key is present
    value =
      if filter_key != "" and filter_value != "" and field in ["headers", "query_params"] and
           operator in ["eq", "not_eq"] do
        %{"key" => filter_key, "value" => filter_value}
      else
        filter_value
      end

    Logger.debug(
      "[Search] add_filter - field: #{field}, value: #{inspect(value)}, operator: #{operator}"
    )

    # Don't add filter if value is nil or empty (for non-map values)
    if (is_binary(value) and value == "") or is_nil(value) do
      Logger.debug("[Search] Skipping add_filter - value is empty")
      {:noreply, socket}
    else
      query = socket.assigns.query_structure

      # Add the condition to the root level (path = "")
      updated_query = QueryHelper.add_condition_with_value(query, "", field, operator, value)

      # Switch to advanced search mode and update the query
      socket =
        socket
        |> assign(:search_mode, "advanced")
        |> assign(:query_structure, updated_query)

      {:noreply, push_patch(socket, to: build_search_url(socket))}
    end
  end

  def handle_event("add_filter_for_url", %{"url" => url, "operator" => operator}, socket) do
    require Logger
    Logger.debug("[Search] add_filter_for_url - url: #{inspect(url)}, operator: #{operator}")

    query = socket.assigns.query_structure

    # Add the condition to the root level (path = "")
    updated_query = QueryHelper.add_condition_with_value(query, "", "url", operator, url)

    # Switch to advanced search mode and update the query
    socket =
      socket
      |> assign(:search_mode, "advanced")
      |> assign(:query_structure, updated_query)

    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  # Prevent form submission for select/dropdown forms (do nothing, just prevent default)
  def handle_event("prevent_submit", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("toggle_simple_search", _params, socket) do
    new_collapsed = !socket.assigns.simple_search_collapsed
    {:noreply, assign(socket, :simple_search_collapsed, new_collapsed)}
  end

  def handle_event("toggle_advanced_search", _params, socket) do
    new_collapsed = !socket.assigns.advanced_search_collapsed
    {:noreply, assign(socket, :advanced_search_collapsed, new_collapsed)}
  end

  # Timeline event handlers

  def handle_event("toggle_timeline", _params, socket) do
    new_collapsed = !socket.assigns.timeline_collapsed
    socket = assign(socket, :timeline_collapsed, new_collapsed)

    # Load timeline data when expanding (if we have valid filters)
    socket =
      if !new_collapsed do
        tenant_id = socket.assigns.current_tenant_id
        date_range = calculate_date_range(socket.assigns.filters, socket.assigns.timezone)

        if tenant_id && date_range != {nil, nil} do
          load_timeline_data(socket, tenant_id, date_range)
        else
          socket
        end
      else
        # Clear timeline data when collapsing
        socket
        |> assign(:timeline_has_data, false)
        |> assign(:timeline_loading, false)
      end

    {:noreply, push_patch(socket, to: build_search_url(socket), replace: true)}
  end

  def handle_event("timeline_zoom", %{"from" => from_str, "to" => to_str}, socket) do
    Logger.info("[Timeline] Zoom event: from=#{from_str}, to=#{to_str}")

    # Parse the ISO8601 timestamps from the client
    with {:ok, from, _} <- DateTime.from_iso8601(from_str),
         {:ok, to, _} <- DateTime.from_iso8601(to_str) do
      # Format dates for datetime-local inputs (YYYY-MM-DDTHH:MM:SS format)
      # Convert from UTC to user's timezone since parse_datetime expects local time
      timezone = socket.assigns.timezone
      from_formatted = format_datetime_local(from, timezone)
      to_formatted = format_datetime_local(to, timezone)

      # Build URL params directly - don't update socket.assigns.filters here
      # Let handle_params detect the change and trigger the search
      existing_params = socket.assigns[:url_params] || %{}

      new_params =
        existing_params
        |> Map.put("time_range", "custom")
        |> Map.put("date_from", from_formatted)
        |> Map.put("date_to", to_formatted)

      path = build_uri_with_all_params("/search", new_params, %{})
      Logger.info("[Timeline] Patching to: #{path}")
      {:noreply, push_patch(socket, to: path)}
    else
      _ ->
        Logger.error("[Timeline] Invalid zoom timestamps: from=#{from_str}, to=#{to_str}")
        {:noreply, socket}
    end
  end

  def handle_event("timeline_reset_zoom", _params, socket) do
    # Reset to default time range (e.g., last 5 minutes)
    filters =
      socket.assigns.filters
      |> Map.put("time_range", "5")
      |> Map.put("date_from", "")
      |> Map.put("date_to", "")

    socket =
      socket
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))

    # Build new URL and patch
    path = build_search_url(socket)
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("advanced_search", _, socket) do
    Logger.info("[Search] Advanced search triggered")

    # Add a timestamp to force handle_params to trigger even if query unchanged
    # This ensures the search always executes when the button is clicked
    socket = assign(socket, :search_timestamp, System.system_time(:millisecond))

    # Build URL with current query
    path = build_search_url(socket)

    # Just navigate - let handle_params load the data
    # This ensures flash messages from load_and_filter_data persist
    {:noreply,
     socket
     |> assign(:expanded_rows, MapSet.new())
     |> assign(:current_page, 1)
     |> push_patch(to: path)}
  end

  # Saved Searches Event Handlers

  def handle_event("show_save_dialog", _, socket) do
    # Pre-fill name if updating an existing saved search
    form_data =
      if socket.assigns.current_saved_search do
        %{
          "name" => socket.assigns.current_saved_search.name,
          "description" => socket.assigns.current_saved_search.description || ""
        }
      else
        %{"name" => "", "description" => ""}
      end

    socket =
      socket
      |> assign(:show_save_dialog, true)
      |> assign(:save_form, to_form(form_data))

    {:noreply, socket}
  end

  def handle_event("hide_save_dialog", _, socket) do
    {:noreply, assign(socket, show_save_dialog: false)}
  end

  def handle_event("show_load_dialog", _, socket) do
    {:noreply, assign(socket, show_load_dialog: true)}
  end

  def handle_event("hide_load_dialog", _, socket) do
    {:noreply, assign(socket, show_load_dialog: false)}
  end

  def handle_event("save_search", params, socket) do
    %{"name" => name, "description" => description} = params
    shared = params["shared"] == "true"
    tenant_id = socket.assigns.current_tenant_id
    user_id = socket.assigns.current_user.id

    result =
      if socket.assigns.current_saved_search do
        # Update existing search - don't include tenant_id or user_id
        attrs = %{
          name: name,
          description: description,
          query_structure: socket.assigns.query_structure,
          search_mode: socket.assigns.search_mode,
          simple_query:
            if(socket.assigns.search_mode == "simple",
              do: socket.assigns.filters["all"],
              else: nil
            ),
          shared: shared
        }

        SavedSearch.update(socket.assigns.current_saved_search, attrs)
      else
        # Create new search - include tenant_id and user_id
        attrs = %{
          name: name,
          description: description,
          query_structure: socket.assigns.query_structure,
          search_mode: socket.assigns.search_mode,
          simple_query:
            if(socket.assigns.search_mode == "simple",
              do: socket.assigns.filters["all"],
              else: nil
            ),
          tenant_id: tenant_id,
          user_id: user_id,
          shared: shared
        }

        SavedSearch.create(attrs)
      end

    case result do
      {:ok, saved_search} ->
        # Reload saved searches list
        saved_searches = load_saved_searches(tenant_id, user_id)

        socket =
          socket
          |> assign(:saved_searches, saved_searches)
          |> assign(:current_saved_search, saved_search)
          |> assign(:query_modified, false)
          |> assign(:show_save_dialog, false)
          |> notify_info("Search saved successfully!")

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to save search: #{inspect(error)}")

        socket =
          socket
          |> notify_error("Failed to save search")

        {:noreply, socket}
    end
  end

  def handle_event("load_search", %{"id" => id}, socket) do
    case Ash.get(SavedSearch, id) do
      {:ok, saved_search} ->
        # Build URL with the loaded search
        url =
          build_search_url(%{
            socket
            | assigns:
                Map.merge(socket.assigns, %{
                  query_structure: saved_search.query_structure,
                  search_mode: saved_search.search_mode
                })
          })

        socket =
          socket
          |> assign(:query_structure, saved_search.query_structure)
          |> assign(:query_modified, false)
          |> assign(:search_mode, saved_search.search_mode)
          |> assign(:current_saved_search, saved_search)
          |> assign(:show_load_dialog, false)
          |> assign(:current_page, 1)
          |> assign(:expanded_rows, MapSet.new())
          |> notify_info("Loaded search: #{saved_search.name}")
          |> load_and_filter_data()
          |> push_patch(to: url)

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to load search: #{inspect(error)}")

        socket =
          socket
          |> notify_error("Failed to load search")

        {:noreply, socket}
    end
  end

  def handle_event("delete_search", %{"id" => id}, socket) do
    case Ash.get(SavedSearch, id) do
      {:ok, saved_search} ->
        case SavedSearch.destroy(saved_search) do
          :ok ->
            # Reload saved searches list
            saved_searches =
              load_saved_searches(
                socket.assigns.current_tenant_id,
                socket.assigns.current_user.id
              )

            # Clear current_saved_search if it was the one deleted
            current_saved_search =
              if socket.assigns.current_saved_search &&
                   socket.assigns.current_saved_search.id == id do
                nil
              else
                socket.assigns.current_saved_search
              end

            socket =
              socket
              |> assign(:saved_searches, saved_searches)
              |> assign(:current_saved_search, current_saved_search)
              |> notify_info("Search deleted")

            {:noreply, socket}

          {:error, error} ->
            Logger.error("Failed to delete search: #{inspect(error)}")

            socket =
              socket
              |> notify_error("Failed to delete search")

            {:noreply, socket}
        end

      {:error, error} ->
        Logger.error("Failed to find search to delete: #{inspect(error)}")

        socket =
          socket
          |> notify_error("Failed to find search")

        {:noreply, socket}
    end
  end

  def handle_event("new_search", _, socket) do
    socket =
      socket
      |> assign(:current_saved_search, nil)
      |> assign(:query_modified, false)
      |> assign(:query_structure, QueryHelper.default_query())
      |> push_patch(to: build_search_url(socket))

    {:noreply, socket}
  end

  @impl true
  def handle_info(:load_data, socket) do
    {:noreply, load_and_filter_data(socket)}
  end

  # Handle progressive timeline loading
  def handle_info({:load_timeline_batch, request, continuation, is_first}, socket) do
    case Timeline.load_timeline_batch(request, continuation) do
      {:ok, buckets, next_continuation} ->
        # Send init event on first batch
        socket =
          if is_first do
            resolution =
              request.resolution || Timeline.calculate_resolution(request.from, request.to)

            socket
            |> push_event("timeline:init", %{
              resolution: to_string(resolution),
              bucket_duration_seconds: Timeline.bucket_duration_seconds(resolution),
              from: DateTime.to_iso8601(request.from),
              to: DateTime.to_iso8601(request.to),
              theme: "dark"
            })
          else
            socket
          end

        # Send data batch
        socket =
          socket
          |> push_event("timeline:data", %{
            buckets:
              Enum.map(buckets, fn b ->
                %{t: DateTime.to_iso8601(b.bucket_start), count: b.count}
              end),
            mode: if(is_first, do: "replace", else: "append"),
            has_more: next_continuation != nil,
            total_count: length(buckets)
          })
          |> assign(:timeline_has_data, socket.assigns.timeline_has_data || length(buckets) > 0)
          |> assign(:timeline_buckets, socket.assigns.timeline_buckets ++ buckets)

        # Load next batch if there's more data
        if next_continuation do
          send(self(), {:load_timeline_batch, request, next_continuation, false})
          {:noreply, socket}
        else
          # Done loading
          resolution =
            request.resolution || Timeline.calculate_resolution(request.from, request.to)

          {:noreply,
           socket
           |> assign(:timeline_loading, false)
           |> assign(:timeline_resolution, resolution)
           |> assign(:timeline_bucket_duration, Timeline.bucket_duration_seconds(resolution))}
        end

      {:error, error} ->
        Logger.error("[Timeline] Failed to load timeline batch: #{inspect(error)}")

        {:noreply,
         socket
         |> assign(:timeline_loading, false)
         |> assign(:timeline_has_data, false)
         |> push_event("timeline:error", %{
           message: "Failed to load timeline",
           code: "query_error"
         })}
    end
  end

  # List of illegal/reserved headers that should never be set in tests
  @illegal_headers [
    "content-length",
    "transfer-encoding",
    "date",
    "connection",
    "keep-alive",
    "host",
    "upgrade",
    "te",
    "trailer",
    "proxy-connection",
    "proxy-authenticate",
    "proxy-authorization"
  ]

  # Filter out illegal headers from flat header map
  defp filter_illegal_headers(headers) when is_map(headers) do
    headers
    |> Enum.reject(fn {name, _value} ->
      downcased = String.downcase(name)
      # Filter out illegal headers and any reactive-proxy-* headers
      downcased in @illegal_headers || String.starts_with?(downcased, "reactive-proxy-")
    end)
    |> Map.new()
  end

  defp filter_illegal_headers(_), do: %{}

  # Private helper to create test from exchange
  defp handle_create_test_from_exchange(request_id, test_type, socket)
       when test_type in [:mock, :assert] do
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    # Load the exchange with all its data
    case ReactiveProxy.Proxy.HttpExchange
         |> Ash.get(request_id, actor: current_user, tenant: tenant_id) do
      {:ok, exchange} ->
        # Check if the exchange has a response (status_code present)
        if exchange.status_code do
          # Parse the URL to get full details
          url_string = exchange.url || "/"
          uri = URI.parse(url_string)

          # Strip query parameters for cleaner test name
          url_without_query =
            if uri.query do
              String.replace(url_string, "?#{uri.query}", "")
            else
              url_string
            end

          # Set name based on test type
          test_name =
            case test_type do
              :mock -> "Mock #{exchange.method} #{url_without_query}"
              :assert -> "Assertion #{exchange.method} #{url_without_query}"
            end

          # Create test from exchange data
          test_params = %{
            tenant_id: tenant_id,
            name: test_name,
            description: "Created from request #{exchange.id}",
            enabled: true,
            type: test_type,
            priority: 100,
            # Start with no conditions, will be added after creation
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
            response_headers: filter_illegal_headers(exchange.response_headers),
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
              # Build conditions: method + URL + mock-id header (for mocks)
              base_conditions = %{
                "0" => %{
                  "type" => "method",
                  "operator" => "equals",
                  "value" => exchange.method || "GET"
                },
                "1" => %{
                  "type" => "url",
                  "operator" => "equals_without_query",
                  "pattern" => exchange.url || "/"
                }
              }

              # For mocks, add a default REACTIVE-PROXY-MOCK-ID header condition
              updated_conditions =
                if test_type == :mock do
                  mock_id = Ash.UUID.generate()

                  Map.put(base_conditions, "2", %{
                    "type" => "header",
                    "field" => "REACTIVE-PROXY-MOCK-ID",
                    "operator" => "equals",
                    "value" => mock_id
                  })
                else
                  base_conditions
                end

              case Ash.update(created_test, %{"conditions" => updated_conditions},
                     actor: current_user,
                     tenant: tenant_id,
                     authorize?: true
                   ) do
                {:ok, _updated_test} ->
                  test_type_name = if test_type == :mock, do: "Mock", else: "Assertion"
                  socket = notify_success(socket, "#{test_type_name} created successfully")
                  {:noreply, socket}

                {:error, update_error} ->
                  Logger.error(
                    "[SearchLive] Failed to update test conditions: #{inspect(update_error)}"
                  )

                  # Still created successfully, just without the condition
                  test_type_name = if test_type == :mock, do: "Mock", else: "Assertion"

                  socket =
                    notify_success(
                      socket,
                      "#{test_type_name} created (without REACTIVE_MOCK_ID condition)"
                    )

                  {:noreply, socket}
              end

            {:error, error} ->
              test_type_name = if test_type == :mock, do: "mock", else: "assertion"
              Logger.error("[SearchLive] Failed to create #{test_type_name}: #{inspect(error)}")
              socket = notify_error(socket, "Failed to create #{test_type_name}")
              {:noreply, socket}
          end
        else
          test_type_name = if test_type == :mock, do: "mock", else: "assertion"
          socket = notify_error(socket, "No response available for this #{test_type_name}")
          {:noreply, socket}
        end

      {:error, _} ->
        socket = notify_error(socket, "Request not found")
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

    # Build query based on search mode
    base_query = ReactiveProxy.Proxy.HttpExchange

    {query, query_error} =
      case socket.assigns.search_mode do
        "advanced" ->
          # Use advanced query builder
          Logger.debug(
            "[Search] Building advanced query from structure: #{inspect(socket.assigns.query_structure)}"
          )

          Logger.debug(
            "[Search] About to call QueryBuilder.build_query with base_query=#{inspect(base_query)}"
          )

          result = QueryBuilder.build_query(base_query, socket.assigns.query_structure)
          Logger.debug("[Search] QueryBuilder.build_query returned: #{inspect(result)}")

          case result do
            {:ok, advanced_query} ->
              Logger.debug(
                "[Search] Advanced query built successfully, query: #{inspect(advanced_query)}"
              )

              # Apply date range filter to advanced query
              advanced_query_with_date =
                case date_range do
                  {from, to} when from != nil and to != nil ->
                    # Round up to_date to end of minute if seconds are 0
                    to_rounded = round_up_to_end_of_minute(to)

                    Logger.info(
                      "[Search] Date range: from=#{inspect(from)} to_original=#{inspect(to)} to_rounded=#{inspect(to_rounded)}"
                    )

                    import Ash.Query
                    filter(advanced_query, requested_at >= ^from and requested_at <= ^to_rounded)

                  {nil, nil} ->
                    advanced_query
                end

              {advanced_query_with_date, nil}

            {:error, error} ->
              Logger.error("[Search] Advanced query build failed: #{inspect(error)}")
              # Fall back to base query
              {Ash.Query.new(base_query), error}
          end

        "simple" ->
          # Use existing simple search filters
          {build_filtered_query(socket.assigns.filters, date_range), nil}
      end

    # Get current tenant from socket
    current_tenant = socket.assigns[:current_tenant]
    current_user = socket.assigns[:current_user]
    # Get the tenant_id for Ash queries
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    # Get total count (without pagination)
    {total_count, count_error} =
      case Ash.count(query, actor: current_user, tenant: tenant_id, timeout: 30_000) do
        {:ok, count} ->
          {count, nil}

        {:error, error} ->
          Logger.error("[Search] Failed to count results: #{inspect(error)}")
          {0, error}
      end

    # Get paginated results - need to load proxy_user relationship and test fields
    paginated_query =
      query
      |> Ash.Query.sort(requested_at: :desc)
      |> Ash.Query.limit(per_page)
      |> Ash.Query.offset(offset)
      |> Ash.Query.load([
        :proxy_user,
        :test_executed,
        :executed_test_id,
        :test_execution_id,
        :test_assertion_failed
      ])

    {exchanges, read_error} =
      case Ash.read(paginated_query, actor: current_user, tenant: tenant_id, timeout: 60_000) do
        {:ok, results} ->
          results =
            results
            |> Enum.map(fn exchange ->
              # Pass the exchange directly, just add proxy_user_name and expanded state
              exchange
              |> Map.put(:proxy_user_name, get_proxy_user_name(exchange))
              |> Map.put(:expanded, false)
            end)

          # Apply complex filters only in simple mode
          # (advanced mode already has all filters in the query)
          filtered_results =
            if socket.assigns.search_mode == "simple" do
              apply_complex_filters(results, socket.assigns.filters)
            else
              results
            end

          {filtered_results, nil}

        {:error, error} ->
          Logger.error("[Search] Failed to load requests: #{inspect(error)}")
          {[], error}
      end

    Logger.info(
      "[Search] Loaded #{length(exchanges)} exchanges for page #{current_page} (total: #{total_count})"
    )

    # Calculate pagination
    total_pages = max(1, div(total_count + per_page - 1, per_page))
    current_page = min(current_page, total_pages)

    socket =
      socket
      |> stream(:http_exchanges, exchanges, reset: true)
      |> assign(:total_count, total_count)
      |> assign(:displayed_count, length(exchanges))
      |> assign(:current_page, current_page)
      |> assign(:total_pages, total_pages)
      |> assign(:per_page, per_page)

    # Add notification if any step failed
    socket =
      cond do
        query_error ->
          Logger.error("[Search] Query build failed, notifying user: #{inspect(query_error)}")
          notify_error(socket, "Search query failed: #{query_error}")

        count_error ->
          Logger.error("[Search] Count query failed, notifying user: #{inspect(count_error)}")
          notify_error(socket, "Failed to count results: #{inspect(count_error)}")

        read_error ->
          Logger.error("[Search] Read query failed, notifying user: #{inspect(read_error)}")
          notify_error(socket, "Failed to load results: #{inspect(read_error)}")

        true ->
          socket
      end

    # Load timeline data if we have a tenant and valid date range
    socket =
      if tenant_id && date_range != {nil, nil} && !socket.assigns.timeline_collapsed do
        load_timeline_data(socket, tenant_id, date_range)
      else
        socket
        |> assign(:timeline_has_data, false)
        |> assign(:timeline_buckets, [])
      end

    socket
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
      :http2_multiplexed,
      :client_ip,
      :proxy_user_id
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
  # Supports both formats: "YYYY-MM-DDTHH:MM" and "YYYY-MM-DDTHH:MM:SS"
  defp parse_datetime("", _timezone), do: nil
  defp parse_datetime(nil, _timezone), do: nil

  defp parse_datetime(datetime_str, timezone) do
    # Try parsing with seconds first, then without
    naive_result =
      case NaiveDateTime.from_iso8601(datetime_str) do
        {:ok, _} = result -> result
        _ -> NaiveDateTime.from_iso8601(datetime_str <> ":00")
      end

    case naive_result do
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
        # Round up to end of minute if seconds are 0
        to_date = round_up_to_end_of_minute(to_date)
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

  # Build search URL with mode and query structure
  defp build_search_url(socket) do
    # Start with existing URL params to preserve them
    existing_params = socket.assigns[:url_params] || %{}

    params = %{
      "search_tab" => socket.assigns.search_mode,
      "timeline_collapsed" => to_string(socket.assigns.timeline_collapsed)
    }

    # Add advanced query structure if in advanced mode
    params =
      if socket.assigns.search_mode == "advanced" do
        encoded = QueryEncoder.encode(socket.assigns.query_structure)
        Map.put(params, "advanced_query", encoded)
      else
        params
      end

    # Add time_range from filters if present
    params =
      case socket.assigns.filters["time_range"] do
        nil ->
          params

        "" ->
          params

        "custom" ->
          params
          |> Map.put("time_range", "custom")
          |> maybe_put("date_from", socket.assigns.filters["date_from"])
          |> maybe_put("date_to", socket.assigns.filters["date_to"])

        time_range ->
          Map.put(params, "time_range", time_range)
      end

    # Remove advanced_query from existing params before merging
    # (it will be re-added from params if we're in advanced mode)
    existing_params = Map.delete(existing_params, "advanced_query")

    # Merge with existing params (new params take precedence)
    combined_params = Map.merge(existing_params, params)

    build_uri_with_all_params("/search", combined_params, %{})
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

  # Load saved searches for a tenant and user
  # Returns both personal searches (user's own) and shared searches (tenant-wide)
  defp load_saved_searches(nil, _user_id), do: []
  defp load_saved_searches(_tenant_id, nil), do: []

  defp load_saved_searches(tenant_id, user_id) when is_binary(tenant_id) and is_binary(user_id) do
    import Ash.Query, only: [filter: 2, sort: 2]
    import Ash.Expr

    SavedSearch
    |> Ash.Query.for_read(:read)
    # Get searches that are either:
    # 1. Created by this user in this tenant, OR
    # 2. Shared searches in this tenant
    |> filter(expr(tenant_id == ^tenant_id and (user_id == ^user_id or shared == true)))
    |> sort(updated_at: :desc)
    |> Ash.read!()
  rescue
    error ->
      Logger.error("Failed to load saved searches: #{inspect(error)}")
      []
  end

  # Check if the current query structure has been modified from the saved search
  defp query_modified?(socket) do
    current_saved_search = socket.assigns[:current_saved_search]
    current_query = socket.assigns[:query_structure]

    case current_saved_search do
      nil ->
        false

      saved_search ->
        # Compare the current query structure with the saved one
        saved_search.query_structure != current_query
    end
  end

  # Helper to assign query structure and update modified status
  defp assign_query_structure(socket, query_structure) do
    socket =
      socket
      |> assign(:query_structure, query_structure)

    assign(socket, :query_modified, query_modified?(socket))
  end

  # Timeline functions

  defp load_timeline_data(socket, tenant_id, {from, to}) do
    # Build an Ecto query with all current filters applied
    # This ensures timeline matches the search results exactly
    base_query = build_timeline_query(socket, tenant_id, from, to)

    # Start async progressive loading - don't block the search results
    # Store the request params for the async handler
    timeline_request = %{
      tenant_id: tenant_id,
      from: from,
      to: to,
      resolution: nil,
      base_query: base_query,
      # Not needed when base_query is provided
      filters: nil,
      offset: 0,
      limit: 50
    }

    # Send message to self to start loading timeline in background
    send(self(), {:load_timeline_batch, timeline_request, nil, true})

    socket
    |> assign(:timeline_loading, true)
    |> assign(:timeline_request, timeline_request)
  end

  defp build_timeline_query(socket, tenant_id, from, to) do
    import Ecto.Query

    # Convert tenant_id to binary UUID
    tenant_id_binary =
      case Ecto.UUID.dump(tenant_id) do
        {:ok, binary} -> binary
        :error -> tenant_id
      end

    # Start with base query (only tenant filter)
    # Must include select clause when using table string instead of schema
    base_query =
      from(e in "http_exchanges",
        where: e.tenant_id == ^tenant_id_binary,
        select: %{
          id: e.id,
          requested_at: e.requested_at,
          method: e.method,
          url: e.url,
          status_code: e.status_code,
          protocol_version: e.protocol_version,
          client_protocol: e.client_protocol,
          query_params: e.query_params,
          request_headers: e.request_headers,
          response_headers: e.response_headers,
          request_text_body: e.request_text_body,
          response_text_body: e.response_text_body,
          response_time_ms: e.response_time_ms
        }
      )

    # Add date range filters only if both from and to are present
    base_query =
      if from && to do
        from(e in base_query,
          where: e.requested_at >= ^from,
          where: e.requested_at <= ^to
        )
      else
        base_query
      end

    # Apply filters based on search mode
    case socket.assigns.search_mode do
      "advanced" ->
        # For advanced mode, rebuild Ash query from query_structure and convert to Ecto
        case QueryBuilder.build_query(
               ReactiveProxy.Proxy.HttpExchange,
               socket.assigns.query_structure
             ) do
          {:ok, ash_query} ->
            # Apply date range filter to Ash query
            ash_query_with_dates =
              if from && to do
                import Ash.Query
                filter(ash_query, requested_at >= ^from and requested_at <= ^to)
              else
                ash_query
              end

            # Convert Ash query to Ecto query
            case Ash.Query.data_layer_query(ash_query_with_dates) do
              {:ok, ecto_query} ->
                # Timeline will strip select clause and use subquery
                ecto_query

              {:error, error} ->
                Logger.warning(
                  "[Timeline] Failed to convert Ash query to Ecto: #{inspect(error)}"
                )

                base_query
            end

          {:error, error} ->
            Logger.warning("[Timeline] Failed to build Ash query: #{inspect(error)}")
            base_query
        end

      "simple" ->
        # For simple mode, apply all simple filters
        apply_simple_filters_to_ecto(base_query, socket.assigns.filters)
    end
  end

  defp apply_simple_filters_to_ecto(query, filters) do
    import Ecto.Query

    query
    |> apply_if(filters["id"], fn q, id ->
      # Support OR filter with | separator
      ids = String.split(id, "|") |> Enum.map(&String.trim/1)
      where(q, [e], e.id in ^ids)
    end)
    |> apply_if(filters["url"], fn q, url ->
      where(q, [e], ilike(e.url, ^"%#{url}%"))
    end)
    |> apply_if(filters["methods"], fn q, methods when is_list(methods) and methods != [] ->
      where(q, [e], e.method in ^methods)
    end)
    |> apply_if(filters["status"], &apply_status_filter/2)
    |> apply_if(filters["protocol"], &apply_protocol_filter/2)
    |> apply_if(filters["client_protocol"], &apply_client_protocol_filter/2)
    |> apply_if(filters["query_params"], fn q, params ->
      # Search in JSONB query_params
      where(q, [e], fragment("? ::text ILIKE ?", e.query_params, ^"%#{params}%"))
    end)
    |> apply_if(filters["headers"], fn q, headers ->
      # Search in both request and response headers
      where(
        q,
        [e],
        fragment(
          "? ::text ILIKE ? OR ? ::text ILIKE ?",
          e.request_headers,
          ^"%#{headers}%",
          e.response_headers,
          ^"%#{headers}%"
        )
      )
    end)
    |> apply_if(filters["body"], fn q, body ->
      # Search in both request and response body
      where(
        q,
        [e],
        fragment(
          "? ILIKE ? OR ? ILIKE ?",
          e.request_text_body,
          ^"%#{body}%",
          e.response_text_body,
          ^"%#{body}%"
        )
      )
    end)
    |> apply_if(filters["response_time_min"], fn q, min ->
      case Integer.parse(min) do
        {min_val, _} -> where(q, [e], e.response_time_ms >= ^min_val)
        :error -> q
      end
    end)
    |> apply_if(filters["response_time_max"], fn q, max ->
      case Integer.parse(max) do
        {max_val, _} -> where(q, [e], e.response_time_ms <= ^max_val)
        :error -> q
      end
    end)
    |> apply_if(filters["all"], fn q, all ->
      # Search across multiple fields
      where(
        q,
        [e],
        ilike(e.url, ^"%#{all}%") or
          fragment(
            "? ::text ILIKE ? OR ? ::text ILIKE ?",
            e.request_headers,
            ^"%#{all}%",
            e.response_headers,
            ^"%#{all}%"
          ) or
          fragment(
            "? ILIKE ? OR ? ILIKE ?",
            e.request_text_body,
            ^"%#{all}%",
            e.response_text_body,
            ^"%#{all}%"
          )
      )
    end)
  end

  defp apply_if(query, nil, _fun), do: query
  defp apply_if(query, "", _fun), do: query
  defp apply_if(query, [], _fun), do: query
  defp apply_if(query, value, fun), do: fun.(query, value)

  defp apply_status_filter(query, status) do
    import Ecto.Query

    case status do
      "2xx" ->
        where(query, [e], e.status_code >= 200 and e.status_code < 300)

      "3xx" ->
        where(query, [e], e.status_code >= 300 and e.status_code < 400)

      "4xx" ->
        where(query, [e], e.status_code >= 400 and e.status_code < 500)

      "5xx" ->
        where(query, [e], e.status_code >= 500 and e.status_code < 600)

      code ->
        case Integer.parse(code) do
          {status_code, _} -> where(query, [e], e.status_code == ^status_code)
          :error -> query
        end
    end
  end

  defp apply_protocol_filter(query, protocol) do
    import Ecto.Query

    case protocol do
      "http1" -> where(query, [e], ilike(e.protocol_version, ^"%1%"))
      "http2" -> where(query, [e], ilike(e.protocol_version, ^"%2%"))
      "none" -> where(query, [e], is_nil(e.protocol_version))
      _ -> query
    end
  end

  defp apply_client_protocol_filter(query, protocol) do
    import Ecto.Query

    case protocol do
      "http1" -> where(query, [e], ilike(e.client_protocol, ^"%1%"))
      "http2" -> where(query, [e], ilike(e.client_protocol, ^"%2%"))
      "none" -> where(query, [e], is_nil(e.client_protocol))
      _ -> query
    end
  end

  # Format DateTime for datetime-local HTML input (YYYY-MM-DDTHH:MM:SS)
  # Note: HTML datetime-local input only supports minutes, but we store seconds
  # for precision when zooming on the timeline
  # Converts UTC to local timezone before formatting
  defp format_datetime_local(%DateTime{} = dt, timezone) do
    local_dt = DateTime.shift_zone!(dt, timezone)

    local_dt
    |> DateTime.truncate(:second)
    |> Calendar.strftime("%Y-%m-%dT%H:%M:%S")
  end

  # Add key to map only if value is not nil or empty
  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Round up datetime to end of minute (59 seconds, 999999 microseconds)
  # Only if the input had no seconds (second == 0)
  defp round_up_to_end_of_minute(%DateTime{second: 0, microsecond: {0, _}} = dt) do
    # User entered time without seconds (e.g., 13:45) - round to end of minute
    %{dt | second: 59, microsecond: {999_999, 6}}
  end

  defp round_up_to_end_of_minute(%DateTime{microsecond: {0, _}} = dt) do
    # User entered time with seconds but no microseconds (e.g., 13:45:38) - round to end of second
    %{dt | microsecond: {999_999, 6}}
  end

  defp round_up_to_end_of_minute(dt), do: dt
end
