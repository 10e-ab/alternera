defmodule ReactiveProxyWeb.SearchLive do
  @moduledoc """
  LiveView for searching historical proxy requests and responses.
  """

  use ReactiveProxyWeb, :live_view
  require Logger
  require Ash.Query
  alias ReactiveProxy.Search.{QueryBuilder, QueryEncoder, QueryHelper, SavedSearch, Timeline}
  alias ReactiveProxy.Settings
  alias ReactiveProxyWeb.JsonFormatter
  alias ReactiveProxyWeb.Live.Hooks.VisibilityHook
  import ReactiveProxyWeb.NotificationHelpers
  import ReactiveProxyWeb.Components.TimelineChart

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  # Page size for pagination and stream limits
  @page_size 20

  # Memory check interval (5 seconds)
  @memory_check_interval 30_000

  # Base fields needed for table display (excludes large body/header fields)
  @table_display_fields [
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
    :rule_evaluation_mode,
    :rule_evaluation_time_us,
    :compiled_rules_version,
    :protocol_version,
    :client_protocol,
    :protocol_negotiated,
    :alpn_protocol,
    :http2_stream_id,
    :http2_multiplexed,
    :client_ip,
    :proxy_user_id
  ]

  @impl true
  def mount(params, _session, socket) do
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    # Load settings and filters
    timezone = (current_user && current_user.timezone) || "UTC"
    {mask_headers, mask_query_params, recording_mode} = get_tenant_settings(tenant_id)
    initial_filters = build_initial_filters(params)
    active_count = count_active_filters(initial_filters)
    query_structure = initialize_query_structure(params)
    saved_searches = load_saved_searches(tenant_id, current_user)
    current_uri = build_uri_with_all_params("/search", params, initial_filters)

    # Attach visibility hook for hibernation support
    socket =
      if connected?(socket) do
        socket
        |> VisibilityHook.attach(restart_timer: {:update_memory, @memory_check_interval})
        |> then(fn s ->
          if Application.get_env(:reactive_proxy, :show_navbar_memory, false) do
            Process.send_after(self(), :update_memory, @memory_check_interval)
          end

          s
        end)
      else
        socket
        |> assign(:tab_hidden, false)
        |> assign(:woke_from_hibernation, false)
      end

    # Initialize socket with all assigns
    socket =
      socket
      |> assign(:page_title, "Search History")
      |> assign(:current_scope, current_user)
      |> assign(:current_user, current_user)
      |> assign(:current_tenant_id, tenant_id)
      |> assign(:current_tenant, current_tenant)
      |> assign(:url_params, params)
      |> assign(:current_uri, current_uri)
      |> assign(:timezone, timezone)
      |> assign(:masking_enabled, true)
      |> assign(:mask_headers, mask_headers)
      |> assign(:mask_query_params, mask_query_params)
      |> assign(:recording_mode, recording_mode)
      |> assign(:probes_enabled, ReactiveProxy.Features.probes_enabled?())
      |> assign(:query_structure, query_structure)
      |> assign(:saved_searches, saved_searches)
      |> assign(:current_saved_search, nil)
      |> assign(:memory_usage, format_memory(get_memory()))
      |> assign_search_state(initial_filters, params, active_count)
      |> assign_pagination_state()
      |> assign_timeline_state(params)
      |> stream(:http_exchanges, [], reset: true)

    # Defer data loading to after mount completes
    if connected?(socket) and active_count > 0 do
      send(self(), :load_data)
    end

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Check for tenant change from URL param (per-tab tenant support)
    socket = maybe_handle_tenant_change(socket, params)

    filters = load_filters_from_params(params, socket.assigns.filters)
    changes = detect_param_changes(params, filters, socket)
    search_filters_collapsed = params["search_filters_collapsed"] == "true"

    socket = maybe_update_timeline_collapsed(socket, changes.timeline_collapsed_changed, params)

    if changes.should_reload do
      handle_params_with_reload(socket, params, filters, changes, search_filters_collapsed)
    else
      handle_params_without_reload(socket, params, filters, changes, search_filters_collapsed)
    end
  end

  defp detect_param_changes(params, filters, socket) do
    new_search_mode = Map.get(params, "search_tab", "simple")
    new_timeline_collapsed = params["timeline_collapsed"] == "true"
    new_timeline_graph = params["timeline_graph"] || "requests"
    new_query_structure = parse_advanced_query(params, socket.assigns.query_structure)

    search_mode_changed = new_search_mode != socket.assigns.search_mode
    timeline_collapsed_changed = new_timeline_collapsed != socket.assigns.timeline_collapsed
    timeline_graph_changed = new_timeline_graph != socket.assigns.timeline_graph
    query_structure_changed = new_query_structure != socket.assigns.query_structure
    filters_changed = filters != socket.assigns.filters

    timestamp_changed =
      Map.get(socket.assigns, :search_timestamp) !=
        Map.get(socket.assigns, :last_search_timestamp)

    should_reload =
      filters_changed || search_mode_changed || query_structure_changed ||
        (new_search_mode == "advanced" && timestamp_changed)

    %{
      new_search_mode: new_search_mode,
      new_query_structure: new_query_structure,
      new_timeline_graph: new_timeline_graph,
      query_structure_changed: query_structure_changed,
      timeline_collapsed_changed: timeline_collapsed_changed,
      timeline_graph_changed: timeline_graph_changed,
      should_reload: should_reload
    }
  end

  defp parse_advanced_query(%{"advanced_query" => encoded}, fallback) when is_binary(encoded) do
    case QueryEncoder.decode(encoded) do
      {:ok, query} -> query
      _ -> fallback
    end
  end

  defp parse_advanced_query(_params, fallback), do: fallback

  defp maybe_update_timeline_collapsed(socket, true, params) do
    assign(socket, :timeline_collapsed, params["timeline_collapsed"] == "true")
  end

  defp maybe_update_timeline_collapsed(socket, false, _params), do: socket

  defp handle_params_with_reload(socket, params, filters, changes, search_filters_collapsed) do
    active_count = count_active_filters(filters)
    current_uri = build_uri_with_all_params("/search", params, filters)

    socket =
      socket
      |> assign(:url_params, params)
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:active_filter_count, active_count)
      |> assign(:current_uri, current_uri)
      |> assign(:search_mode, changes.new_search_mode)
      |> assign(:query_structure, changes.new_query_structure)
      |> assign(:timeline_graph, changes.new_timeline_graph)
      |> assign(:search_filters_collapsed, search_filters_collapsed)
      |> assign(:last_search_timestamp, Map.get(socket.assigns, :search_timestamp))
      # Clear timeline cache when filters change (data is now stale)
      |> assign(:timeline_cache, %{})
      |> assign(:timeline_cache_key, nil)
      |> maybe_load_data()

    {:noreply, socket}
  end

  defp handle_params_without_reload(socket, params, filters, changes, search_filters_collapsed) do
    socket =
      cond do
        changes.timeline_graph_changed ->
          # Graph type changed - update assign and load data for new graph if needed
          current_uri = build_uri_with_all_params("/search", params, filters)

          socket
          |> assign(:url_params, params)
          |> assign(:current_uri, current_uri)
          |> assign(:timeline_graph, changes.new_timeline_graph)
          |> assign(:search_filters_collapsed, search_filters_collapsed)
          |> maybe_load_timeline_for_graph(changes.new_timeline_graph)

        changes.query_structure_changed ->
          current_uri = build_uri_with_all_params("/search", params, filters)

          socket
          |> assign(:url_params, params)
          |> assign(:current_uri, current_uri)
          |> assign(:query_structure, changes.new_query_structure)
          |> assign(:search_filters_collapsed, search_filters_collapsed)

        true ->
          assign(socket, :search_filters_collapsed, search_filters_collapsed)
      end

    {:noreply, socket}
  end

  # Load timeline data for a specific graph if not cached
  defp maybe_load_timeline_for_graph(socket, graph_type) do
    if socket.assigns.timeline_collapsed do
      socket
    else
      # Check if we have cached data for this graph type
      cache = socket.assigns.timeline_cache
      cached = Map.get(cache, graph_type)

      if cached do
        # Use cached data - push to JS
        push_cached_timeline_data(socket, graph_type, cached)
      else
        # Need to load data for this graph type
        tenant_id = socket.assigns.current_tenant_id
        date_range = calculate_date_range(socket.assigns.filters, socket.assigns.timezone)

        if tenant_id && date_range do
          load_timeline_data(socket, tenant_id, date_range, graph_type)
        else
          socket
        end
      end
    end
  end

  # Push cached timeline data to JavaScript
  defp push_cached_timeline_data(socket, graph_type, cached) do
    socket
    |> push_event("timeline:init", %{
      graph_type: graph_type,
      resolution: to_string(cached.resolution),
      bucket_duration_seconds: cached.bucket_duration_seconds,
      from: DateTime.to_iso8601(cached.from),
      to: DateTime.to_iso8601(cached.to),
      theme: "dark"
    })
    |> push_event("timeline:data", %{
      graph_type: graph_type,
      buckets: cached.buckets,
      mode: "replace",
      has_more: false,
      total_count: cached.total_count
    })
    |> assign(:timeline_has_data, cached.buckets != [])
    |> assign(:timeline_loading, false)
    |> assign(:timeline_resolution, cached.resolution)
    |> assign(:timeline_bucket_duration, cached.bucket_duration_seconds)
    |> assign(:timeline_total_count, cached.total_count)
  end

  defp maybe_load_data(socket) do
    if connected?(socket), do: load_and_filter_data(socket), else: socket
  end

  @impl true
  def handle_event("search", _params, socket) do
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
    # Ensure search_tab uses current search_mode (not potentially stale url_params)
    url_params = Map.put(socket.assigns.url_params, "search_tab", socket.assigns.search_mode)
    path = build_uri_with_all_params("/search", url_params, initial_filters)

    socket =
      socket
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:active_filter_count, 0)
      |> assign(:current_uri, path)
      |> push_patch(to: path, replace: true)

    {:noreply, socket}
  end

  def handle_event("toggle_expand", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    is_expanding = not MapSet.member?(expanded_rows, row_id)

    updated_rows =
      if is_expanding do
        MapSet.put(expanded_rows, row_id)
      else
        MapSet.delete(expanded_rows, row_id)
      end

    socket = assign(socket, :expanded_rows, updated_rows)

    socket =
      if is_expanding do
        maybe_fetch_row_details(socket, row_id)
      else
        # Force re-render by re-inserting into stream
        case get_exchange_from_db(row_id, socket) do
          {:ok, exchange} ->
            stream_insert(socket, :http_exchanges, exchange, limit: @page_size)

          _ ->
            socket
        end
      end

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

  def handle_event("sort", %{"field" => field, "direction" => direction}, socket) do
    Logger.info("[Search] Sort event received: field=#{field}, direction=#{direction}")
    sort_field = parse_sort_field(field)
    sort_direction = parse_sort_direction(direction)
    Logger.info("[Search] Parsed sort: field=#{sort_field}, direction=#{sort_direction}")

    socket =
      socket
      |> assign(:sort_field, sort_field)
      |> assign(:sort_direction, sort_direction)
      |> assign(:current_page, 1)
      |> load_and_filter_data(skip_timeline: true)

    {:noreply, socket}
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
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]
    record_type = params["record_type"] || params["record-type"]

    record = find_record_by_id_and_type(record_id, record_type, socket)
    socket = maybe_prettify_body(socket, body_id, record)
    {:noreply, socket}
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

  # Handle create_spy - creates a test with type :spy
  def handle_event("create_assertion", %{"request_id" => request_id}, socket) do
    handle_create_test_from_exchange(request_id, :spy, socket)
  end

  # Handle create_probe - creates a test with type :probe
  def handle_event("create_probe", %{"request_id" => request_id}, socket) do
    handle_create_test_from_exchange(request_id, :probe, socket)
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

          {:error, reason} ->
            Logger.error("[Search] Failed to read body file #{file_path}: #{inspect(reason)}")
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
    current_user = socket.assigns[:current_user]
    current_tenant = socket.assigns[:current_tenant]

    if current_tenant do
      case Settings.add_host_to_ignore_list(current_tenant.id, url, current_user) do
        {:ok, _tenant} ->
          # Extract host for notification message
          host =
            case URI.parse(url) do
              %URI{host: host} when is_binary(host) -> host
              _ -> url
            end

          {:noreply, notify_success(socket, "Added #{host} to ignore list")}

        {:error, :already_ignored} ->
          {:noreply, notify_info(socket, "Host is already in the ignore list")}

        {:error, :invalid_host} ->
          {:noreply, notify_error(socket, "Unable to extract host from URL")}

        {:error, reason} ->
          Logger.error(
            "[Search] Failed to add host to ignore list for #{url}: #{inspect(reason)}"
          )

          {:noreply, notify_error(socket, "Failed to update ignore list")}
      end
    else
      {:noreply, notify_error(socket, "No tenant associated with current user")}
    end
  end

  def handle_event("ignore_domain", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]
    current_tenant = socket.assigns[:current_tenant]

    if current_tenant do
      case Settings.add_domain_to_ignore_list(current_tenant.id, url, current_user) do
        {:ok, _tenant} ->
          # Extract domain for notification message
          domain =
            case URI.parse(url) do
              %URI{host: host} when is_binary(host) -> Settings.extract_top_domain(host)
              _ -> url
            end

          {:noreply, notify_success(socket, "Added domain #{domain} to ignore list")}

        {:error, :already_ignored} ->
          {:noreply, notify_info(socket, "Domain is already in the ignore list")}

        {:error, :invalid_domain} ->
          {:noreply, notify_error(socket, "Unable to extract domain from URL")}

        {:error, reason} ->
          Logger.error(
            "[Search] Failed to add domain to ignore list for #{url}: #{inspect(reason)}"
          )

          {:noreply, notify_error(socket, "Failed to update ignore list")}
      end
    else
      {:noreply, notify_error(socket, "No tenant associated with current user")}
    end
  end

  def handle_event("add_host_to_file_storage", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]
    current_tenant = socket.assigns[:current_tenant]

    if current_tenant do
      case Settings.add_host_to_file_storage_domains(current_tenant.id, url, current_user) do
        {:ok, _tenant, host} ->
          {:noreply, notify_success(socket, "Added #{host} to file storage domains")}

        {:error, :already_in_list} ->
          {:noreply, notify_info(socket, "Host is already in the file storage domains list")}

        {:error, :invalid_host} ->
          {:noreply, notify_error(socket, "Unable to extract host from URL")}

        {:error, reason} ->
          Logger.error(
            "[Search] Failed to add host to file storage domains for #{url}: #{inspect(reason)}"
          )

          {:noreply, notify_error(socket, "Failed to update file storage domains")}
      end
    else
      Logger.error(
        "[Search] No tenant associated with current user when adding host to file storage domains"
      )

      {:noreply, notify_error(socket, "No tenant associated with current user")}
    end
  end

  def handle_event("add_domain_to_file_storage", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]
    current_tenant = socket.assigns[:current_tenant]

    if current_tenant do
      case Settings.add_domain_to_file_storage_domains(current_tenant.id, url, current_user) do
        {:ok, _tenant, domain} ->
          {:noreply, notify_success(socket, "Added domain #{domain} to file storage domains")}

        {:error, :already_in_list} ->
          {:noreply, notify_info(socket, "Domain is already in the file storage domains list")}

        {:error, :invalid_domain} ->
          {:noreply, notify_error(socket, "Unable to extract domain from URL")}

        {:error, reason} ->
          Logger.error(
            "[Search] Failed to add domain to file storage domains for #{url}: #{inspect(reason)}"
          )

          {:noreply, notify_error(socket, "Failed to update file storage domains")}
      end
    else
      Logger.error(
        "[Search] No tenant associated with current user when adding domain to file storage domains"
      )

      {:noreply, notify_error(socket, "No tenant associated with current user")}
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
    index = SafeParams.to_index(index_str)
    updated_query = QueryHelper.remove_condition(query, path, index)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("update_condition_field", params, socket) do
    path = params["path"]
    index_str = params["index"]
    field = params["field"] || ""

    query = socket.assigns.query_structure
    index = SafeParams.to_index(index_str)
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
    index = SafeParams.to_index(index_str)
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
    index = SafeParams.to_index(index_str)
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
    index = SafeParams.to_index(index_str)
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
    new_collapsed = !socket.assigns.search_filters_collapsed

    # Update URL with new collapsed state
    url_params =
      if new_collapsed do
        Map.put(socket.assigns.url_params, "search_filters_collapsed", "true")
      else
        Map.delete(socket.assigns.url_params, "search_filters_collapsed")
      end

    path = build_uri_with_all_params("/search", url_params, socket.assigns.filters)
    {:noreply, push_patch(socket, to: path, replace: true)}
  end

  def handle_event("toggle_advanced_search", _params, socket) do
    new_collapsed = !socket.assigns.search_filters_collapsed

    # Update URL with new collapsed state (uses same param as simple search)
    url_params =
      if new_collapsed do
        Map.put(socket.assigns.url_params, "search_filters_collapsed", "true")
      else
        Map.delete(socket.assigns.url_params, "search_filters_collapsed")
      end

    path = build_uri_with_all_params("/search", url_params, socket.assigns.filters)
    {:noreply, push_patch(socket, to: path, replace: true)}
  end

  # Timeline event handlers

  def handle_event("toggle_timeline", _params, socket) do
    new_collapsed = !socket.assigns.timeline_collapsed
    socket = assign(socket, :timeline_collapsed, new_collapsed)

    # Load timeline data when expanding (if we have valid filters)
    socket =
      if new_collapsed do
        # Clear timeline data when collapsing
        socket
        |> assign(:timeline_has_data, false)
        |> assign(:timeline_loading, false)
      else
        tenant_id = socket.assigns.current_tenant_id
        date_range = calculate_date_range(socket.assigns.filters, socket.assigns.timezone)

        if tenant_id && date_range != {nil, nil} do
          load_timeline_data(socket, tenant_id, date_range)
        else
          socket
        end
      end

    {:noreply, push_patch(socket, to: build_search_url(socket), replace: true)}
  end

  # Handle timeline visibility toggle from JS hook (receives boolean values)
  def handle_event("timeline_toggle_visibility", %{"visible" => visible}, socket) do
    # Convert boolean or string to boolean
    collapsed =
      case visible do
        true -> false
        false -> true
        "true" -> false
        "false" -> true
        _ -> socket.assigns.timeline_collapsed
      end

    socket = assign(socket, :timeline_collapsed, collapsed)

    # Load timeline data when expanding (if we have valid filters)
    socket =
      if collapsed do
        # Clear timeline data when collapsing
        socket
        |> assign(:timeline_has_data, false)
        |> assign(:timeline_loading, false)
      else
        tenant_id = socket.assigns.current_tenant_id

        if tenant_id do
          date_range = calculate_date_range(socket.assigns.filters, socket.assigns.timezone)
          load_timeline_data(socket, tenant_id, date_range)
        else
          socket
        end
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

  def handle_event("switch_timeline_graph", %{"graph" => graph_type}, socket) do
    # Validate graph type
    valid_types = ["requests", "status_codes", "response_time", "body_size"]

    if graph_type in valid_types and graph_type != socket.assigns.timeline_graph do
      # Update URL params with new graph type - don't assign yet, let handle_params do it
      url_params = Map.put(socket.assigns.url_params, "timeline_graph", graph_type)

      # Build URL manually to include the new graph type
      query =
        url_params
        |> Enum.filter(fn {_k, v} -> v != nil and v != "" end)
        |> URI.encode_query()

      path = if query == "", do: "/search", else: "/search?#{query}"
      {:noreply, push_patch(socket, to: path)}
    else
      {:noreply, socket}
    end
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
          simple_query: nil,
          shared: shared
        }

        SavedSearch.update(socket.assigns.current_saved_search, attrs,
          actor: socket.assigns.current_user,
          tenant: tenant_id
        )
      else
        # Create new search - include tenant_id and user_id
        attrs = %{
          name: name,
          description: description,
          query_structure: socket.assigns.query_structure,
          search_mode: socket.assigns.search_mode,
          simple_query: nil,
          tenant_id: tenant_id,
          user_id: user_id,
          shared: shared
        }

        SavedSearch.create(attrs, actor: socket.assigns.current_user, tenant: tenant_id)
      end

    case result do
      {:ok, saved_search} ->
        # Reload saved searches list
        saved_searches = load_saved_searches(tenant_id, socket.assigns.current_user)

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
    case Ash.get(SavedSearch, id,
           actor: socket.assigns.current_user,
           tenant: socket.assigns.current_tenant_id
         ) do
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
    current_user = socket.assigns.current_user

    case Ash.get(SavedSearch, id,
           actor: current_user,
           tenant: socket.assigns.current_tenant_id
         ) do
      {:ok, saved_search} ->
        case SavedSearch.destroy(saved_search,
               actor: current_user,
               tenant: socket.assigns.current_tenant_id
             ) do
          :ok ->
            # Reload saved searches list
            saved_searches =
              load_saved_searches(
                socket.assigns.current_tenant_id,
                socket.assigns.current_user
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

  def handle_event("run_gc", _params, socket) do
    :erlang.garbage_collect(self())
    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # Allowed sort fields for search results
  @sort_fields ~w(requested_at method url status_code response_time_ms)a

  defp maybe_prettify_body(socket, _body_id, nil), do: socket

  defp maybe_prettify_body(socket, body_id, record) do
    tenant_id = socket.assigns.current_user.current_tenant_id

    case ReactiveProxy.DataMasker.get_displayable_body_content(record, tenant_id, nil) do
      {:ok, :text, content} -> try_prettify_json(socket, body_id, content)
      _ -> socket
    end
  end

  defp try_prettify_json(socket, body_id, content) do
    case JsonFormatter.prettify_json(content) do
      {:ok, prettified} ->
        has_nested = check_has_nested_json(content)

        push_event(socket, "update_body_display", %{
          "body_id" => body_id,
          "content" => prettified,
          "is_prettified" => true,
          "has_nested" => has_nested
        })

      :error ->
        socket
    end
  end

  defp check_has_nested_json(content) do
    case Jason.decode(content) do
      {:ok, json} -> JsonFormatter.has_nested_json?(json)
      _ -> false
    end
  end

  defp parse_sort_field(nil), do: :requested_at
  defp parse_sort_field(""), do: :requested_at

  defp parse_sort_field(field) when is_binary(field) do
    field_atom = String.to_existing_atom(field)

    if field_atom in @sort_fields do
      field_atom
    else
      :requested_at
    end
  rescue
    ArgumentError -> :requested_at
  end

  defp parse_sort_direction("asc"), do: :asc
  defp parse_sort_direction("desc"), do: :desc
  defp parse_sort_direction(_), do: :desc

  @impl true
  def handle_info(:load_data, socket) do
    {:noreply, load_and_filter_data(socket)}
  end

  # Handle progressive timeline loading
  def handle_info({:load_timeline_batch, request, continuation, is_first}, socket) do
    graph_type = Map.get(request, :graph_type, "requests")

    # Ignore stale async loads if user has switched to a different graph type
    if graph_type != socket.assigns.timeline_graph do
      Logger.debug(
        "[Timeline] Ignoring stale batch for #{graph_type}, current graph is #{socket.assigns.timeline_graph}"
      )

      {:noreply, socket}
    else
      handle_timeline_batch(socket, request, continuation, is_first, graph_type)
    end
  end

  # Messages from SimpleSearchTab component
  def handle_info(:simple_search, socket) do
    handle_event("search", %{}, socket)
  end

  def handle_info({:update_simple_filters, filters}, socket) do
    handle_event("update_filters", %{"filters" => filters}, socket)
  end

  def handle_info(:clear_simple_filters, socket) do
    handle_event("clear_filters", %{}, socket)
  end

  def handle_info(:toggle_simple_search, socket) do
    handle_event("toggle_simple_search", %{}, socket)
  end

  # Messages from AdvancedSearchTab component
  def handle_info(:toggle_advanced_search, socket) do
    handle_event("toggle_advanced_search", %{}, socket)
  end

  def handle_info(:toggle_search_mode, socket) do
    handle_event("toggle_search_mode", %{}, socket)
  end

  def handle_info({:update_query_structure, query}, socket) do
    socket = assign_query_structure(socket, query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_info({:update_advanced_filters, filters}, socket) do
    handle_event("update_filters", %{"filters" => filters}, socket)
  end

  def handle_info(:advanced_search, socket) do
    handle_event("advanced_search", %{}, socket)
  end

  def handle_info({:saved_search_updated, saved_search}, socket) do
    saved_searches =
      load_saved_searches(
        socket.assigns.current_tenant_id,
        socket.assigns.current_user
      )

    socket =
      socket
      |> assign(:saved_searches, saved_searches)
      |> assign(:current_saved_search, saved_search)
      |> assign(:query_modified, false)
      |> notify_info("Search saved successfully!")

    {:noreply, socket}
  end

  def handle_info({:load_saved_search, saved_search}, socket) do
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
  end

  def handle_info({:saved_search_deleted, id}, socket) do
    saved_searches =
      load_saved_searches(
        socket.assigns.current_tenant_id,
        socket.assigns.current_user
      )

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
  end

  def handle_info({:new_saved_search, query}, socket) do
    socket =
      socket
      |> assign(:current_saved_search, nil)
      |> assign(:query_modified, false)
      |> assign(:query_structure, query)
      |> push_patch(to: build_search_url(socket))

    {:noreply, socket}
  end

  def handle_info({:notify_error, message}, socket) do
    {:noreply, notify_error(socket, message)}
  end

  # Memory monitoring - don't reschedule if tab is hidden (allows hibernation)
  def handle_info(:update_memory, socket) do
    unless socket.assigns.tab_hidden do
      Process.send_after(self(), :update_memory, @memory_check_interval)
    end

    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # Catch-all for unexpected messages - helps diagnose wake-up issues
  def handle_info(unexpected_msg, socket) do
    Logger.error(
      "[SearchLive] Received unexpected message: #{inspect(unexpected_msg, limit: 200)}"
    )

    {:noreply, socket}
  end

  defp handle_timeline_batch(socket, request, continuation, is_first, graph_type) do
    # Route to appropriate data loader based on graph type
    result = load_timeline_batch_for_graph(graph_type, request, continuation)

    case result do
      {:ok, buckets, next_continuation} ->
        resolution =
          request.resolution || Timeline.calculate_resolution(request.from, request.to)

        bucket_duration_seconds = Timeline.bucket_duration_seconds(resolution)

        # Send init event on first batch
        socket =
          if is_first do
            socket
            |> push_event("timeline:init", %{
              graph_type: graph_type,
              resolution: to_string(resolution),
              bucket_duration_seconds: bucket_duration_seconds,
              from: DateTime.to_iso8601(request.from),
              to: DateTime.to_iso8601(request.to),
              theme: "dark"
            })
          else
            socket
          end

        # Format buckets for JS based on graph type
        formatted_buckets = format_timeline_buckets(graph_type, buckets)

        # Send data batch to JS
        socket =
          socket
          |> push_event("timeline:data", %{
            graph_type: graph_type,
            buckets: formatted_buckets,
            mode: if(is_first, do: "replace", else: "append"),
            has_more: next_continuation != nil,
            total_count: length(buckets)
          })
          |> assign(:timeline_has_data, socket.assigns.timeline_has_data || buckets != [])

        # Load next batch if there's more data
        if next_continuation do
          send(self(), {:load_timeline_batch, request, next_continuation, false})
          {:noreply, socket}
        else
          # Done loading - cache the result
          total_count = count_timeline_total(graph_type, buckets)

          cache_entry = %{
            buckets: formatted_buckets,
            resolution: resolution,
            bucket_duration_seconds: bucket_duration_seconds,
            from: request.from,
            to: request.to,
            total_count: total_count
          }

          updated_cache = Map.put(socket.assigns.timeline_cache, graph_type, cache_entry)

          {:noreply,
           socket
           |> assign(:timeline_loading, false)
           |> assign(:timeline_resolution, resolution)
           |> assign(:timeline_bucket_duration, bucket_duration_seconds)
           |> assign(:timeline_total_count, total_count)
           |> assign(:timeline_cache, updated_cache)}
        end

      {:error, error} ->
        Logger.error("[Timeline] Failed to load timeline batch: #{inspect(error)}")

        {:noreply,
         socket
         |> assign(:timeline_loading, false)
         |> assign(:timeline_has_data, false)
         |> push_event("timeline:error", %{
           graph_type: graph_type,
           message: "Failed to load timeline",
           code: "query_error"
         })}
    end
  end

  # Load batch for specific graph type
  defp load_timeline_batch_for_graph("requests", request, continuation) do
    Timeline.load_timeline_batch(request, continuation)
  end

  defp load_timeline_batch_for_graph("status_codes", request, continuation) do
    alias ReactiveProxy.Search.TimelineStatusCodes
    TimelineStatusCodes.load_timeline_batch(request, continuation)
  end

  defp load_timeline_batch_for_graph("response_time", request, continuation) do
    alias ReactiveProxy.Search.TimelineResponseTime
    TimelineResponseTime.load_timeline_batch(request, continuation)
  end

  defp load_timeline_batch_for_graph("body_size", request, continuation) do
    alias ReactiveProxy.Search.TimelineBodySize
    TimelineBodySize.load_timeline_batch(request, continuation)
  end

  defp load_timeline_batch_for_graph(_unknown, request, continuation) do
    # Fallback to requests
    Timeline.load_timeline_batch(request, continuation)
  end

  # Format buckets for JS based on graph type
  defp format_timeline_buckets("requests", buckets) do
    Enum.map(buckets, fn b ->
      %{t: DateTime.to_iso8601(b.bucket_start), count: b.count}
    end)
  end

  defp format_timeline_buckets("status_codes", buckets) do
    Enum.map(buckets, fn b ->
      %{
        t: DateTime.to_iso8601(b.bucket_start),
        status_2xx: Map.get(b, :status_2xx, 0),
        status_3xx: Map.get(b, :status_3xx, 0),
        status_4xx: Map.get(b, :status_4xx, 0),
        status_5xx: Map.get(b, :status_5xx, 0)
      }
    end)
  end

  defp format_timeline_buckets("response_time", buckets) do
    # Convert from milliseconds (DB) to microseconds (JS formatMicroseconds expects μs)
    Enum.map(buckets, fn b ->
      %{
        t: DateTime.to_iso8601(b.bucket_start),
        avg: Map.get(b, :avg_response_time, 0) * 1000,
        p95: Map.get(b, :p95_response_time, 0) * 1000,
        max: Map.get(b, :max_response_time, 0) * 1000
      }
    end)
  end

  defp format_timeline_buckets("body_size", buckets) do
    Enum.map(buckets, fn b ->
      %{
        t: DateTime.to_iso8601(b.bucket_start),
        request_size: Map.get(b, :avg_request_size, 0),
        response_size: Map.get(b, :avg_response_size, 0),
        max_request_size: Map.get(b, :max_request_size, 0),
        max_response_size: Map.get(b, :max_response_size, 0)
      }
    end)
  end

  defp format_timeline_buckets(_unknown, buckets) do
    format_timeline_buckets("requests", buckets)
  end

  # Count total for caching
  defp count_timeline_total("requests", buckets) do
    Enum.reduce(buckets, 0, fn b, acc -> acc + Map.get(b, :count, 0) end)
  end

  defp count_timeline_total("status_codes", buckets) do
    Enum.reduce(buckets, 0, fn b, acc ->
      acc + Map.get(b, :status_2xx, 0) + Map.get(b, :status_3xx, 0) +
        Map.get(b, :status_4xx, 0) + Map.get(b, :status_5xx, 0)
    end)
  end

  defp count_timeline_total(_, buckets), do: length(buckets)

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
       when test_type in [:mock, :spy, :probe] do
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    case ReactiveProxy.Proxy.HttpExchange
         |> Ash.get(request_id, actor: current_user, tenant: tenant_id) do
      {:ok, exchange} ->
        if exchange.status_code do
          do_create_test_from_exchange(exchange, test_type, tenant_id, current_user, socket)
        else
          test_type_name = test_type_lowercase(test_type)
          {:noreply, notify_error(socket, "No response available for this #{test_type_name}")}
        end

      {:error, error} ->
        Logger.error("[Search] Failed to get exchange #{request_id}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Request not found")}
    end
  end

  defp do_create_test_from_exchange(exchange, test_type, tenant_id, current_user, socket) do
    test_params = build_search_test_params(exchange, test_type, tenant_id)

    case Ash.create(ReactiveProxy.Testing.Test, test_params,
           actor: current_user,
           tenant: tenant_id,
           authorize?: true
         ) do
      {:ok, created_test} ->
        update_search_test_conditions(
          created_test,
          exchange,
          test_type,
          tenant_id,
          current_user,
          socket
        )

      {:error, error} ->
        test_type_name = test_type_lowercase(test_type)
        Logger.error("[SearchLive] Failed to create #{test_type_name}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to create #{test_type_name}")}
    end
  end

  defp build_search_test_params(exchange, test_type, tenant_id) do
    url_string = exchange.url || "/"
    url_without_query = strip_url_query_params(url_string)
    test_name = "#{test_type_titlecase(test_type)} #{exchange.method} #{url_without_query}"

    %{
      tenant_id: tenant_id,
      name: test_name,
      description: "Created from request #{exchange.id}",
      enabled: true,
      type: test_type,
      priority: 100,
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
      response_delay_ms: 0,
      assertions: %{},
      client_ip: exchange.client_ip,
      user_agent: exchange.user_agent,
      created_from_request_id: exchange.id
    }
  end

  defp strip_url_query_params(url_string) do
    uri = URI.parse(url_string)
    if uri.query, do: String.replace(url_string, "?#{uri.query}", ""), else: url_string
  end

  defp update_search_test_conditions(
         created_test,
         exchange,
         test_type,
         tenant_id,
         current_user,
         socket
       ) do
    conditions = build_search_test_conditions(exchange, test_type)

    case Ash.update(created_test, %{"conditions" => conditions},
           actor: current_user,
           tenant: tenant_id,
           authorize?: true
         ) do
      {:ok, _updated_test} ->
        test_type_name = test_type_titlecase(test_type)
        {:noreply, notify_success(socket, "#{test_type_name} created successfully")}

      {:error, update_error} ->
        Logger.error("[SearchLive] Failed to update test conditions: #{inspect(update_error)}")
        test_type_name = test_type_titlecase(test_type)

        {:noreply,
         notify_success(socket, "#{test_type_name} created (without REACTIVE_MOCK_ID condition)")}
    end
  end

  defp build_search_test_conditions(exchange, test_type) do
    base = %{
      "0" => %{"type" => "method", "operator" => "equals", "value" => exchange.method || "GET"},
      "1" => %{
        "type" => "url",
        "operator" => "equals_without_query",
        "pattern" => exchange.url || "/"
      }
    }

    if test_type == :mock do
      Map.put(base, "2", %{
        "type" => "header",
        "field" => "REACTIVE-PROXY-TEST-ID",
        "operator" => "equals",
        "value" => Ash.UUID.generate()
      })
    else
      base
    end
  end

  defp test_type_titlecase(:mock), do: "Mock"
  defp test_type_titlecase(:spy), do: "Spy"
  defp test_type_titlecase(:probe), do: "Probe"

  defp test_type_lowercase(:mock), do: "mock"
  defp test_type_lowercase(_), do: "assertion"

  defp load_and_filter_data(socket, opts \\ []) do
    skip_timeline = Keyword.get(opts, :skip_timeline, false)
    per_page = @page_size
    date_range = calculate_date_range(socket.assigns.filters, socket.assigns.timezone)
    current_page = socket.assigns.current_page
    offset = (current_page - 1) * per_page

    {query, query_error} = build_search_query(socket.assigns, date_range)

    current_user = socket.assigns[:current_user]
    tenant_id = get_tenant_id(socket.assigns)

    {total_count, count_error} = count_query_results(query, current_user, tenant_id)

    {exchanges, read_error} =
      load_exchanges(query, socket.assigns, current_user, tenant_id, per_page, offset)

    log_search_results(exchanges, current_page, total_count, socket.assigns)

    socket
    |> apply_search_results(exchanges, total_count, per_page, current_page)
    |> handle_search_errors(query_error, count_error, read_error)
    |> maybe_load_timeline_data(skip_timeline, tenant_id, date_range)
  end

  defp build_search_query(assigns, date_range) do
    base_query = ReactiveProxy.Proxy.HttpExchange

    case assigns.search_mode do
      "advanced" -> build_advanced_query(base_query, assigns.query_structure, date_range)
      "simple" -> {build_filtered_query(assigns.filters, date_range), nil}
    end
  end

  defp build_advanced_query(base_query, query_structure, date_range) do
    Logger.debug("[Search] Building advanced query from structure: #{inspect(query_structure)}")

    case QueryBuilder.build_query(base_query, query_structure) do
      {:ok, query} ->
        Logger.debug("[Search] Advanced query built successfully")
        # Apply select to avoid loading large body/header fields
        query =
          query
          |> Ash.Query.select(@table_display_fields)
          |> apply_date_range_to_query(date_range)

        {query, nil}

      {:error, error} ->
        Logger.error("[Search] Advanced query build failed: #{inspect(error)}")
        {Ash.Query.new(base_query), error}
    end
  end

  defp apply_date_range_to_query(query, {from, to}) when not is_nil(from) and not is_nil(to) do
    to_rounded = round_up_to_end_of_minute(to)
    Logger.info("[Search] Date range: from=#{inspect(from)} to_rounded=#{inspect(to_rounded)}")

    import Ash.Query
    filter(query, requested_at >= ^from and requested_at <= ^to_rounded)
  end

  defp apply_date_range_to_query(query, _), do: query

  defp get_tenant_id(%{current_tenant: tenant}) when not is_nil(tenant), do: tenant.id
  defp get_tenant_id(_), do: nil

  defp count_query_results(query, current_user, tenant_id) do
    case Ash.count(query, actor: current_user, tenant: tenant_id, timeout: 30_000) do
      {:ok, count} ->
        {count, nil}

      {:error, error} ->
        Logger.error("[Search] Failed to count results: #{inspect(error)}")
        {0, error}
    end
  end

  defp load_exchanges(query, assigns, current_user, tenant_id, per_page, offset) do
    paginated_query = build_paginated_query(query, assigns, per_page, offset)

    case Ash.read(paginated_query, actor: current_user, tenant: tenant_id, timeout: 60_000) do
      {:ok, results} ->
        exchanges = prepare_exchanges(results)
        filtered = apply_mode_specific_filters(exchanges, assigns)
        {filtered, nil}

      {:error, error} ->
        Logger.error("[Search] Failed to load requests: #{inspect(error)}")
        {[], error}
    end
  end

  defp build_paginated_query(query, assigns, per_page, offset) do
    Logger.info(
      "[Search] Applying sort: field=#{assigns.sort_field}, direction=#{assigns.sort_direction}"
    )

    query
    |> Ash.Query.sort([{assigns.sort_field, assigns.sort_direction}, {:id, :desc}])
    |> Ash.Query.limit(per_page)
    |> Ash.Query.offset(offset)
    |> Ash.Query.load([
      :test_executed,
      :executed_test_id,
      :test_execution_id,
      :test_assertion_failed,
      proxy_user:
        Ash.Query.select(ReactiveProxy.Accounts.ProxyUser, [:id, :username, :display_name])
    ])
  end

  defp prepare_exchanges(results) do
    Enum.map(results, fn exchange ->
      exchange
      |> Map.put(:proxy_user_name, get_proxy_user_name(exchange))
      |> Map.put(:expanded, false)
    end)
  end

  defp apply_mode_specific_filters(exchanges, %{search_mode: "simple", filters: filters}) do
    apply_complex_filters(exchanges, filters)
  end

  defp apply_mode_specific_filters(exchanges, _assigns), do: exchanges

  defp log_search_results(exchanges, current_page, total_count, assigns) do
    first_results =
      exchanges
      |> Enum.take(3)
      |> Enum.map(fn e ->
        %{
          id: String.slice(e.id, 0, 8),
          requested_at: e.requested_at,
          method: e.method,
          status: e.status_code
        }
      end)

    Logger.info(
      "[Search] Loaded #{length(exchanges)} exchanges for page #{current_page} (total: #{total_count}), sort: #{assigns.sort_field}/#{assigns.sort_direction}, first 3: #{inspect(first_results)}"
    )
  end

  defp apply_search_results(socket, exchanges, total_count, per_page, current_page) do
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

  defp handle_search_errors(socket, query_error, count_error, read_error) do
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
  end

  defp maybe_load_timeline_data(socket, true, _tenant_id, _date_range), do: socket

  defp maybe_load_timeline_data(socket, false, tenant_id, date_range)
       when not is_nil(tenant_id) and date_range != {nil, nil} do
    if socket.assigns.timeline_collapsed do
      clear_timeline_data(socket)
    else
      load_timeline_data(socket, tenant_id, date_range)
    end
  end

  defp maybe_load_timeline_data(socket, false, _tenant_id, _date_range) do
    clear_timeline_data(socket)
  end

  defp clear_timeline_data(socket) do
    socket
    |> assign(:timeline_has_data, false)
  end

  # Build a filtered query with all search filters applied at the database level
  defp build_filtered_query(filters, date_range) do
    import Ash.Query
    alias ReactiveProxy.Search.QueryBuilder

    # Add fields needed for filtering (only when filter requires scanning body/headers)
    fields =
      if needs_extra_fields_for_filters?(filters) do
        @table_display_fields ++
          [
            :request_headers,
            :response_headers,
            :query_params,
            :request_text_body,
            :response_text_body
          ]
      else
        @table_display_fields
      end

    ReactiveProxy.Proxy.HttpExchange
    |> apply_date_filter(date_range)
    |> select(fields)
    |> QueryBuilder.apply_id_filter(filters["id"])
    |> QueryBuilder.apply_method_filter(filters["methods"])
    |> QueryBuilder.apply_url_filter(filters["url"])
    |> QueryBuilder.apply_status_filter(filters["status"])
    |> QueryBuilder.apply_protocol_filter(filters["protocol"])
    |> QueryBuilder.apply_client_protocol_filter(filters["client_protocol"])
    |> QueryBuilder.apply_response_time_filter(
      filters["response_time_min"],
      filters["response_time_max"]
    )
    |> QueryBuilder.apply_body_size_filter(:request_body_size, filters["request_body_size"])
    |> QueryBuilder.apply_body_size_filter(:response_body_size, filters["response_body_size"])
    |> QueryBuilder.apply_headers_filter(filters["headers"])
    |> QueryBuilder.apply_query_params_filter(filters["query_params"])
    |> QueryBuilder.apply_body_filter(filters["body"])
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
      filters["body"] not in [nil, ""]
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
        # Use custom date range, default missing dates to now
        now = DateTime.utc_now()
        from_date = parse_datetime(filters["date_from"], timezone) || now
        to_date = parse_datetime(filters["date_to"], timezone) || now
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
      # Don't count default time_range value
      {"time_range", "5"} -> false
      {"time_range", value} -> value != nil and value != ""
      {_, value} -> value != nil and value != ""
    end)
  end

  # Helper function to find record by ID and type
  defp find_record_by_id_and_type(record_id, type, socket) do
    # Get tenant from socket if provided, otherwise skip tenant filtering
    # This is used for body display which may not always have socket context
    current_tenant = if socket, do: socket.assigns[:current_tenant], else: nil
    tenant_id = if current_tenant, do: current_tenant.id, else: nil
    current_user = if socket, do: socket.assigns[:current_user], else: nil

    opts =
      if tenant_id do
        [actor: current_user, tenant: tenant_id]
      else
        # Fall back to SystemActor when there's no user context (e.g., system-level operations)
        [actor: ReactiveProxy.SystemActor.new()]
      end

    case ReactiveProxy.Proxy.HttpExchange |> Ash.get(record_id, opts) do
      {:ok, exchange} ->
        # Return the appropriate part based on type
        case type do
          "probe" ->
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

    # Single query with preload instead of two separate queries
    case Ash.get(ReactiveProxy.Proxy.HttpExchange, exchange_id,
           actor: current_user,
           tenant: tenant_id,
           load: [:proxy_user]
         ) do
      {:ok, exchange} ->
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

    # Single query with all needed preloads (instead of two separate queries)
    case Ash.get(ReactiveProxy.Proxy.HttpExchange, exchange_id,
           actor: current_user,
           tenant: tenant_id,
           load: [
             :proxy_user,
             :request_text_body,
             :request_binary_body,
             :response_text_body,
             :response_binary_body,
             :request_headers,
             :response_headers,
             :query_params
           ]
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

      {:error, error} ->
        Logger.warning(
          "[Search] Failed to fetch row details for #{exchange_id}: #{inspect(error)}"
        )

        socket
    end
  end

  # Load filters from URL params
  defp load_filters_from_params(params, default_filters) do
    %{
      "id" => get_filter(params, default_filters, "id"),
      "methods" => parse_methods_filter(params, default_filters),
      "status" => get_filter(params, default_filters, "status"),
      "protocol" => get_filter(params, default_filters, "protocol"),
      "client_protocol" => get_filter(params, default_filters, "client_protocol"),
      "url" => get_filter(params, default_filters, "url"),
      "query_params" => get_filter(params, default_filters, "query_params"),
      "headers" => get_filter(params, default_filters, "headers"),
      "body" => get_filter(params, default_filters, "body"),
      "response_time_min" => get_filter(params, default_filters, "response_time_min"),
      "response_time_max" => get_filter(params, default_filters, "response_time_max"),
      "request_body_size" => get_filter(params, default_filters, "request_body_size"),
      "response_body_size" => get_filter(params, default_filters, "response_body_size"),
      "row_limit" => get_filter(params, default_filters, "row_limit", "100"),
      "time_range" => get_filter(params, default_filters, "time_range"),
      "date_from" => get_filter(params, default_filters, "date_from"),
      "date_to" => get_filter(params, default_filters, "date_to")
    }
  end

  defp get_filter(params, defaults, key, fallback \\ "") do
    params[key] || defaults[key] || fallback
  end

  defp parse_methods_filter(params, default_filters) do
    cond do
      params["methods[]"] && is_list(params["methods[]"]) ->
        params["methods[]"]

      params["methods"] && is_list(params["methods"]) ->
        params["methods"]

      is_binary(params["methods"]) && params["methods"] != "" ->
        String.split(params["methods"], ",")

      true ->
        default_filters["methods"] || []
    end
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
        {_key, list} when is_list(list) -> list != []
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

    if query_parts != [] do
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
      "timeline_collapsed" => to_string(socket.assigns.timeline_collapsed),
      "timeline_graph" => socket.assigns.timeline_graph,
      "search_filters_collapsed" => to_string(socket.assigns.search_filters_collapsed)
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

  # Load saved searches for a tenant and user
  # Returns both personal searches (user's own) and shared searches (tenant-wide)
  defp load_saved_searches(nil, _current_user), do: []
  defp load_saved_searches(_tenant_id, nil), do: []

  defp load_saved_searches(tenant_id, %{id: user_id} = current_user) when is_binary(tenant_id) do
    import Ash.Query, only: [filter: 2, sort: 2]
    import Ash.Expr

    SavedSearch
    |> Ash.Query.for_read(:read, %{}, actor: current_user)
    # Get searches that are either:
    # 1. Created by this user in this tenant, OR
    # 2. Shared searches in this tenant
    |> filter(expr(tenant_id == ^tenant_id and (user_id == ^user_id or shared == true)))
    |> sort(updated_at: :desc)
    |> Ash.read!(actor: current_user, tenant: tenant_id)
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

  # Load timeline data for the current graph type (from socket assigns)
  defp load_timeline_data(socket, tenant_id, {from, to}) do
    graph_type = socket.assigns.timeline_graph
    load_timeline_data(socket, tenant_id, {from, to}, graph_type)
  end

  # Load timeline data for a specific graph type
  defp load_timeline_data(socket, tenant_id, {from, to}, graph_type) do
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
      graph_type: graph_type,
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

    tenant_id_binary = convert_tenant_id_to_binary(tenant_id)
    base_query = build_timeline_base_query(tenant_id_binary, from, to)
    apply_timeline_search_mode(socket, base_query, tenant_id_binary, from, to)
  end

  defp convert_tenant_id_to_binary(tenant_id) do
    case Ecto.UUID.dump(tenant_id) do
      {:ok, binary} -> binary
      :error -> tenant_id
    end
  end

  defp build_timeline_base_query(tenant_id_binary, from, to) do
    import Ecto.Query

    base =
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

    if from && to do
      from(e in base, where: e.requested_at >= ^from, where: e.requested_at <= ^to)
    else
      base
    end
  end

  defp apply_timeline_search_mode(
         %{assigns: %{search_mode: "advanced"}} = socket,
         base_query,
         tenant_id_binary,
         from,
         to
       ) do
    build_advanced_timeline_query(socket, base_query, tenant_id_binary, from, to)
  end

  defp apply_timeline_search_mode(
         %{assigns: %{search_mode: "simple"}} = socket,
         base_query,
         _tenant_id_binary,
         _from,
         _to
       ) do
    apply_simple_filters_to_ecto(base_query, socket.assigns.filters)
  end

  defp build_advanced_timeline_query(socket, base_query, tenant_id_binary, from, to) do
    import Ecto.Query

    case QueryBuilder.build_query(
           ReactiveProxy.Proxy.HttpExchange,
           socket.assigns.query_structure
         ) do
      {:ok, ash_query} ->
        ash_query_with_dates = apply_date_range_to_ash_query(ash_query, from, to)
        convert_ash_to_ecto_with_tenant(ash_query_with_dates, tenant_id_binary, base_query)

      {:error, error} ->
        Logger.warning("[Timeline] Failed to build Ash query: #{inspect(error)}")
        base_query
    end
  end

  defp apply_date_range_to_ash_query(ash_query, nil, _to), do: ash_query
  defp apply_date_range_to_ash_query(ash_query, _from, nil), do: ash_query

  defp apply_date_range_to_ash_query(ash_query, from, to) do
    import Ash.Query
    filter(ash_query, requested_at >= ^from and requested_at <= ^to)
  end

  defp convert_ash_to_ecto_with_tenant(ash_query, tenant_id_binary, base_query) do
    import Ecto.Query

    case Ash.Query.data_layer_query(ash_query) do
      {:ok, ecto_query} ->
        from(e in ecto_query, where: e.tenant_id == ^tenant_id_binary)

      {:error, error} ->
        Logger.warning("[Timeline] Failed to convert Ash query to Ecto: #{inspect(error)}")
        base_query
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
      # Escape LIKE wildcards to prevent pattern injection
      escaped_url = QueryBuilder.escape_like_pattern(url)
      where(q, [e], ilike(e.url, ^"%#{escaped_url}%"))
    end)
    |> apply_if(filters["methods"], fn q, methods when is_list(methods) and methods != [] ->
      where(q, [e], e.method in ^methods)
    end)
    |> apply_if(filters["status"], &apply_status_filter/2)
    |> apply_if(filters["protocol"], &apply_protocol_filter/2)
    |> apply_if(filters["client_protocol"], &apply_client_protocol_filter/2)
    |> apply_if(filters["query_params"], fn q, params ->
      # Search in JSONB query_params (escape LIKE wildcards)
      escaped_params = QueryBuilder.escape_like_pattern(params)
      where(q, [e], fragment("? ::text ILIKE ?", e.query_params, ^"%#{escaped_params}%"))
    end)
    |> apply_if(filters["headers"], fn q, headers ->
      # Search in both request and response headers (escape LIKE wildcards)
      escaped_headers = QueryBuilder.escape_like_pattern(headers)

      where(
        q,
        [e],
        fragment(
          "? ::text ILIKE ? OR ? ::text ILIKE ?",
          e.request_headers,
          ^"%#{escaped_headers}%",
          e.response_headers,
          ^"%#{escaped_headers}%"
        )
      )
    end)
    |> apply_if(filters["body"], fn q, body ->
      # Search in both request and response body (escape LIKE wildcards)
      escaped_body = QueryBuilder.escape_like_pattern(body)

      where(
        q,
        [e],
        fragment(
          "? ILIKE ? OR ? ILIKE ?",
          e.request_text_body,
          ^"%#{escaped_body}%",
          e.response_text_body,
          ^"%#{escaped_body}%"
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
  end

  defp apply_if(query, nil, _fun), do: query
  defp apply_if(query, "", _fun), do: query
  defp apply_if(query, [], _fun), do: query
  defp apply_if(query, value, fun), do: fun.(query, value)

  defp apply_status_filter(query, "2xx") do
    import Ecto.Query
    where(query, [e], e.status_code >= 200 and e.status_code < 300)
  end

  defp apply_status_filter(query, "3xx") do
    import Ecto.Query
    where(query, [e], e.status_code >= 300 and e.status_code < 400)
  end

  defp apply_status_filter(query, "4xx") do
    import Ecto.Query
    where(query, [e], e.status_code >= 400 and e.status_code < 500)
  end

  defp apply_status_filter(query, "5xx") do
    import Ecto.Query
    where(query, [e], e.status_code >= 500 and e.status_code < 600)
  end

  defp apply_status_filter(query, code) do
    import Ecto.Query

    case Integer.parse(code) do
      {status_code, _} -> where(query, [e], e.status_code == ^status_code)
      :error -> query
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

  # Mount helper functions

  @default_filters %{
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

  defp build_initial_filters(params) do
    Map.merge(@default_filters, Map.take(params, Map.keys(@default_filters)))
    |> Enum.map(fn {k, v} -> {k, v || @default_filters[k]} end)
    |> Enum.into(%{})
  end

  # Handle tenant change from URL parameter (per-tab tenant support)
  defp maybe_handle_tenant_change(socket, params) do
    new_tenant_id = Map.get(params, "tenant_id")
    current_tenant_id = socket.assigns[:current_tenant_id]

    cond do
      is_nil(new_tenant_id) or new_tenant_id == "" ->
        socket

      new_tenant_id == current_tenant_id ->
        socket

      true ->
        user = socket.assigns.current_user

        case ReactiveProxyWeb.LiveUserAuth.resolve_tenant_from_params(params, user) do
          {:ok, tenant} ->
            Logger.info("[SearchLive] Switching tenant from #{current_tenant_id} to #{tenant.id}")

            {mask_headers, mask_query_params, recording_mode} = get_tenant_settings(tenant.id)
            saved_searches = load_saved_searches(tenant.id, user)

            socket
            |> assign(:current_tenant_id, tenant.id)
            |> assign(:current_tenant, tenant)
            |> assign(
              :current_user,
              %{user | current_tenant: tenant, current_tenant_id: tenant.id}
            )
            |> assign(:mask_headers, mask_headers)
            |> assign(:mask_query_params, mask_query_params)
            |> assign(:recording_mode, recording_mode)
            |> assign(:saved_searches, saved_searches)
            |> stream(:http_exchanges, [], reset: true)

          {:error, _reason} ->
            socket
        end
    end
  end

  defp get_tenant_settings(tenant_id) do
    mask_headers = Settings.get_mask_headers(tenant_id)
    mask_query_params = Settings.get_mask_query_params(tenant_id)

    recording_mode =
      if tenant_id do
        Settings.get_recording_mode(tenant_id)
      else
        :record_all
      end

    {mask_headers, mask_query_params, recording_mode}
  end

  defp initialize_query_structure(params) do
    case params["advanced_query"] do
      nil ->
        QueryHelper.default_query()

      encoded ->
        case QueryEncoder.decode(encoded) do
          {:ok, query} -> query
          _ -> QueryHelper.default_query()
        end
    end
  end

  defp assign_search_state(socket, filters, params, active_count) do
    socket
    |> assign(:filters, filters)
    |> assign(:filter_form, to_form(filters))
    |> assign(:active_filter_count, active_count)
    |> assign(:search_mode, Map.get(params, "search_tab", "simple"))
    |> assign(:search_filters_collapsed, params["search_filters_collapsed"] == "true")
    |> assign(:query_modified, false)
    |> assign(:show_save_dialog, false)
    |> assign(:show_load_dialog, false)
    |> assign(:save_form, to_form(%{"name" => "", "description" => "", "shared" => "false"}))
    |> assign(:search_shared, false)
    |> assign(:show_test_details, false)
  end

  defp assign_timeline_state(socket, params) do
    socket
    |> assign(:timeline_collapsed, params["timeline_collapsed"] == "true")
    |> assign(:timeline_graph, params["timeline_graph"] || "requests")
    |> assign(:timeline_loading, false)
    |> assign(:timeline_has_data, false)
    |> assign(:timeline_total_count, 0)
    |> assign(:timeline_resolution, nil)
    |> assign(:timeline_bucket_duration, 60)
    # Cache stores computed data per graph type to avoid re-fetching when switching
    # Format: %{"requests" => %{data: [...], request_hash: "..."}, "status_codes" => nil, ...}
    |> assign(:timeline_cache, %{})
    |> assign(:timeline_cache_key, nil)
  end

  defp assign_pagination_state(socket) do
    socket
    |> assign(:total_count, 0)
    |> assign(:displayed_count, 0)
    |> assign(:current_page, 1)
    |> assign(:per_page, @page_size)
    |> assign(:total_pages, 0)
    |> assign(:expanded_rows, MapSet.new())
    |> assign(:sort_field, :requested_at)
    |> assign(:sort_direction, :desc)
  end

  defp get_memory do
    {:memory, memory} = Process.info(self(), :memory)
    memory
  end

  defp format_memory(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_memory(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_memory(bytes), do: "#{Float.round(bytes / 1_048_576, 2)} MB"
end
