defmodule ReactiveProxyWeb.ProxyMonitorLive do
  @moduledoc """
  LiveView for monitoring proxy requests and responses in real-time.
  Displays streaming requests/responses with visual linking.
  """

  use ReactiveProxyWeb, :live_view
  require Logger
  require Ash.Query

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Proxy.CertificateError
  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Proxy.PassthroughStatsCollector
  alias ReactiveProxyWeb.JsonFormatter
  alias ReactiveProxy.Proxy.WebSocketSession
  import ReactiveProxyWeb.NotificationHelpers
  import ReactiveProxyWeb.Components.PassthroughStatsComponent
  import ReactiveProxyWeb.CertificateErrorComponents

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  # Telemetry event prefixes
  @telemetry_prefix [:reactive_proxy, :live_view, :proxy_monitor]
  @health_check_interval 5_000

  # Page size for pagination and stream limits
  # Controls both the number of items loaded per page and the max items in DOM
  @page_size 20

  @impl true
  def mount(params, _session, socket) do
    # Log mount event with connection status
    _mount_type = if connected?(socket), do: "connected", else: "static"

    # Emit telemetry event for mount
    :telemetry.execute(
      @telemetry_prefix ++ [:mount],
      %{count: 1},
      %{connected: connected?(socket), pid: self()}
    )

    # Load user settings for auto-pause configuration and timezone
    current_user = socket.assigns.current_user
    auto_pause_enabled = (current_user && current_user.auto_pause_on_expand) || false
    timezone = (current_user && current_user.timezone) || "UTC"

    # Load tenant settings for masking/redaction
    tenant_id = current_user && current_user.current_tenant_id

    # Get recording mode for passthrough traffic UI
    recording_mode =
      if tenant_id do
        Settings.get_recording_mode(tenant_id)
      else
        :record_all
      end

    # Load rate limit stats
    rate_limit_stats =
      if tenant_id do
        http_stats =
          ReactiveProxy.RateLimiting.RateLimitChecker.get_current_stats(tenant_id, :http)

        websocket_stats =
          ReactiveProxy.RateLimiting.RateLimitChecker.get_current_stats(tenant_id, :websocket)

        http_mode = ReactiveProxy.RateLimiting.RateLimitManager.get_mode(tenant_id, :http)

        websocket_mode =
          ReactiveProxy.RateLimiting.RateLimitManager.get_mode(tenant_id, :websocket)

        %{
          http: http_stats,
          websocket: websocket_stats,
          http_mode: http_mode,
          websocket_mode: websocket_mode
        }
      else
        %{http: %{}, websocket: %{}, http_mode: :recording, websocket_mode: :recording}
      end

    mask_headers = Settings.get_mask_headers(tenant_id)
    mask_query_params = Settings.get_mask_query_params(tenant_id)

    # Initialize filters from URL parameters if present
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
      "row_limit" => "500"
    }

    # Load filters from URL params
    filters = load_filters_from_params(params, initial_filters)

    # Read time_range from URL, default to 5 minutes
    time_range = parse_time_range(Map.get(params, "time_range"), 5)

    # Read custom date range from URL params
    date_from = Map.get(params, "date_from", "")
    date_to = Map.get(params, "date_to", "")

    # Calculate actual date range (for both custom and preset time ranges)
    {from_date, to_date} = calculate_date_range(time_range, date_from, date_to, timezone)

    # Get total count for pagination
    total_count =
      count_http_exchanges_with_date_range(from_date, to_date, socket.assigns.current_user)

    # Load first page of data with pagination
    per_page = @page_size

    exchanges =
      load_http_exchanges_with_date_range(
        from_date,
        to_date,
        filters,
        socket.assigns.current_user,
        page: 1,
        per_page: per_page
      )

    # Apply filters to initial data
    filtered_exchanges = apply_filters(exchanges, filters)
    active_count = count_active_filters(filters)

    # Read active tab from URL params, default to "recorded"
    active_tab = Map.get(params, "monitor_tab", "recorded")

    # Parse collapsed statistics state (applies to all panels)
    stats_collapsed = parse_pause_param(Map.get(params, "stats_collapsed"))

    # Store all URL params for building current_uri
    time_range_str = if time_range == :custom, do: "custom", else: to_string(time_range)

    url_params =
      params
      |> Map.put("monitor_tab", active_tab)
      |> Map.put("time_range", time_range_str)
      |> Map.put("stats_collapsed", to_string(stats_collapsed))
      |> then(fn p ->
        if time_range == :custom do
          p
          |> Map.put("date_from", date_from)
          |> Map.put("date_to", date_to)
        else
          p
          |> Map.delete("date_from")
          |> Map.delete("date_to")
        end
      end)

    # Build current_uri from params for navbar link preservation
    current_uri = build_current_uri(url_params)

    socket =
      socket
      |> assign(:page_title, "Proxy Monitor")
      |> assign(:current_scope, socket.assigns.current_user)
      |> assign(:current_tenant_id, tenant_id)
      |> assign(:recording_mode, recording_mode)
      |> assign(:rate_limit_stats, rate_limit_stats)
      |> assign(:current_uri, current_uri)
      |> assign(:url_params, url_params)
      |> assign_new(:return_to, fn -> current_uri end)
      |> assign(:last_request_id, get_last_request_id(exchanges))
      |> assign(:expanded_rows, MapSet.new())
      |> stream_configure(:http_exchanges,
        dom_id: fn
          %{row_id: row_id} when not is_nil(row_id) -> row_id
          %{id: id} -> id
        end
      )
      |> stream(:http_exchanges, filtered_exchanges, reset: true)
      |> assign(:displayed_count, length(filtered_exchanges))
      |> assign(:total_count, total_count)
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:active_filter_count, active_count)
      |> assign(:filter_timer, nil)
      |> assign(:paused, false)
      |> assign(:manually_paused, false)
      |> assign(:pending_updates, 0)
      |> assign(:auto_pause_enabled, auto_pause_enabled)
      |> assign(:filter_errors, %{})
      |> assign(:timezone, timezone)
      |> assign(:masking_enabled, true)
      |> assign(:mask_headers, mask_headers)
      |> assign(:mask_query_params, mask_query_params)
      # Pagination for recorded traffic
      |> assign(:recorded_page, 1)
      |> assign(:recorded_per_page, @page_size)
      |> assign(:recorded_total_count, total_count)
      |> assign(:recorded_time_range, time_range)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:new_messages_count, 0)
      |> assign(:circuit_breaker_open, false)
      |> assign(:message_count, 0)
      |> assign(:mount_time, System.system_time(:millisecond))
      |> assign(:last_health_check_time, System.system_time(:millisecond))
      |> assign(:message_rate, 0.0)
      |> assign(:dropped_messages, 0)
      |> assign(:message_queue_len, 0)
      |> assign(:memory_usage, "0 KB")
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:active_tab, active_tab)
      |> assign(:stats_collapsed, stats_collapsed)
      |> assign(:filters_collapsed, false)
      |> assign(:passthrough_stats, %{
        intentional: %{connections: 0, bytes_sent: 0, bytes_received: 0, hosts: %{}},
        fallback: %{count: 0, fallback_rate: 0.0, reasons: %{}, hosts: %{}},
        http: %{
          requests: 0,
          avg_response_time_ms: 0,
          requests_per_second: 0.0,
          status_codes: %{},
          hosts: %{}
        }
      })
      |> assign(:hosts_data, empty_hosts_data())
      |> assign(:hosts_loading, false)
      |> assign(:hosts_page, 1)
      |> assign(:hosts_per_page, @page_size)
      |> assign(:hosts_sort_by, :last_accessed)
      |> assign(:hosts_sort_order, :desc)
      |> assign(:hosts_filter, "")
      |> assign(:new_hosts_count, 0)
      # Single time_range from URL params used across all features
      |> assign(:time_range, time_range)
      |> assign(:rules_time_range, time_range)
      |> assign(:ws_time_range, time_range)
      # Pagination for applied rules
      |> assign(:rules_page, 1)
      |> assign(:rules_per_page, @page_size)
      |> assign(:rules_total_count, 0)
      |> assign(:expanded_rules, MapSet.new())
      |> assign(:new_rules_count, 0)
      # Initialize Applied Rules filters
      |> assign(:rules_filters, %{
        "rule_name" => "",
        "host" => "",
        "method" => "",
        "status" => "all",
        "path" => ""
      })
      |> then(fn socket ->
        assign(socket, :filter_form, to_form(socket.assigns.rules_filters))
      end)
      |> assign(:rules_active_filter_count, 0)
      # Initialize map for tracking hosts to prevent duplicates
      |> assign(:passthrough_hosts_map, %{})
      # Initialize stream for passthrough hosts
      |> stream(:passthrough_hosts, [], reset: true)
      # Initialize WebSocket data
      |> assign(:ws_stats, %{
        active_sessions: 0,
        total_sessions: 0,
        messages_sent: 0,
        messages_received: 0
      })
      |> assign(:selected_ws_session, nil)
      |> assign(:ws_sessions_empty, true)
      # Pagination for WebSocket sessions
      |> assign(:ws_page, 1)
      |> assign(:ws_per_page, @page_size)
      |> assign(:ws_total_count, 0)
      |> assign(:new_ws_sessions_count, 0)
      # Initialize WebSocket session filters from URL params
      |> then(fn socket ->
        initial_ws_session_filters = %{
          "url" => "",
          "status" => "all",
          "upstream_host" => ""
        }

        ws_session_filters =
          load_ws_session_filters_from_params(params, initial_ws_session_filters)

        active_count = count_active_ws_session_filters(ws_session_filters)

        socket
        |> assign(:ws_session_filters, ws_session_filters)
        |> assign(:ws_session_filter_form, to_form(ws_session_filters))
        |> assign(:ws_session_active_filter_count, active_count)
      end)
      |> stream(:websocket_sessions, [], reset: true)
      |> stream(:websocket_messages, [], reset: true)
      # Initialize WebSocket message filters from URL params
      |> then(fn socket ->
        initial_ws_message_filters = %{
          "session_id" => "",
          "url" => "",
          "direction" => "all",
          "message_type" => "all",
          "time_range" => to_string(time_range),
          "payload" => "",
          "size_min" => "",
          "size_max" => "",
          "row_limit" => "20"
        }

        ws_message_filters =
          load_ws_message_filters_from_params(params, initial_ws_message_filters)

        active_count = count_active_ws_message_filters(ws_message_filters)

        socket
        |> assign(:ws_message_filters, ws_message_filters)
        |> assign(:ws_message_filter_form, to_form(ws_message_filters))
        |> assign(:ws_messages_displayed_count, 0)
        |> assign(:ws_messages_total_count, 0)
        |> assign(:ws_active_filter_count, active_count)
      end)
      |> assign(:expanded_ws_messages, MapSet.new())
      # Pagination for WebSocket messages
      |> assign(:ws_messages_page, 1)
      |> assign(:ws_messages_per_page, @page_size)
      |> assign(:new_ws_messages_count, 0)
      |> stream(:ws_messages_stream, [], reset: true)
      # Initialize errors tab
      |> assign(:errors_page, 1)
      |> assign(:errors_per_page, @page_size)
      |> assign(:errors_total_count, 0)
      |> assign(:errors_displayed_count, 0)
      |> assign(:new_errors_count, 0)
      |> assign(:errors_time_range, time_range)
      |> assign(:error_filters, %{
        "host" => "",
        "message" => "",
        "direction" => ""
      })
      |> assign(
        :error_filter_form,
        to_form(%{
          "host" => "",
          "message" => "",
          "direction" => ""
        })
      )
      |> assign(:errors_active_filter_count, 0)
      |> stream(:error_exchanges, [], reset: true)
      # Initialize stream for rule executions
      |> stream(:rule_executions, [], reset: true)

    socket =
      if connected?(socket) do
        # Subscribe to tenant-specific PubSub channels for real-time updates
        # Require tenant_id for proper isolation
        if tenant_id do
          # Ensure tenant_id is a string (convert from binary UUID if needed)
          tenant_id_str =
            case tenant_id do
              <<_::128>> -> Ecto.UUID.cast!(tenant_id)
              str when is_binary(str) -> str
            end

          # Subscribe to tenant-specific batched streams via StreamBuffer
          # Build tenant-specific stream types: :http_exchanges_tenant_123, etc.
          tenant_streams = [
            String.to_atom("http_exchanges_tenant_#{tenant_id_str}"),
            String.to_atom("websocket_messages_tenant_#{tenant_id_str}"),
            String.to_atom("certificate_errors_tenant_#{tenant_id_str}"),
            String.to_atom("rule_executions_tenant_#{tenant_id_str}"),
            String.to_atom("passthrough_stats_tenant_#{tenant_id_str}"),
            String.to_atom("rate_limit_stats_tenant_#{tenant_id_str}")
          ]

          ReactiveProxy.StreamBuffer.subscribe(
            tenant_streams,
            self(),
            active_tab: socket.assigns.active_tab,
            paused: socket.assigns.paused
          )

          # Monitor StreamBuffer to detect crashes and resubscribe (OTP pattern)
          stream_buffer_ref = Process.monitor(ReactiveProxy.StreamBuffer)

          # Keep direct PubSub for websocket_sessions (not part of StreamBuffer)
          Phoenix.PubSub.subscribe(
            ReactiveProxy.PubSub,
            "proxy:#{tenant_id_str}:websocket_sessions"
          )

          Logger.info(
            "[ProxyMonitor] Subscribed to StreamBuffer and topics for tenant #{tenant_id_str}"
          )

          assign(socket, :stream_buffer_ref, stream_buffer_ref)
        else
          # Log warning if no tenant_id - this shouldn't happen in production
          Logger.warning(
            "[ProxyMonitor] No tenant_id found for user #{inspect(current_user && current_user.id)} - real-time updates disabled"
          )

          assign(socket, :stream_buffer_ref, nil)
        end

        # Check if this is a reconnect by looking for a mount_count in session
        reconnect =
          if socket.assigns[:mount_count] && socket.assigns.mount_count > 0 do
            Logger.warning(
              "[ProxyMonitor] WebSocket RECONNECTED - Session restored, PID: #{inspect(self())}"
            )

            # Emit telemetry for reconnect
            :telemetry.execute(
              @telemetry_prefix ++ [:reconnect],
              %{count: 1},
              %{pid: self(), mount_count: socket.assigns.mount_count + 1}
            )

            true
          else
            Logger.info(
              "[ProxyMonitor] LiveView connected (first mount), subscribing to PubSub channels"
            )

            false
          end

        # Start health monitoring
        Process.send_after(self(), :monitor_health, @health_check_interval)

        # Track mount count for reconnect detection
        socket
        |> assign(:mount_count, (socket.assigns[:mount_count] || 0) + 1)
        |> assign(:is_reconnect, reconnect)
        # Load initial tab data if a specific tab is requested in URL
        |> load_tab_data(active_tab)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Handle URL parameter changes from push_patch
    # This is called when filters change and URL is updated
    filters =
      load_filters_from_params(params, %{
        "all" => "",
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
        "row_limit" => "500"
      })

    # Check for tab parameter change
    new_tab = Map.get(params, "monitor_tab", "recorded")
    tab_changed = new_tab != socket.assigns.active_tab

    # Check for time_range parameter change
    new_time_range = parse_time_range(Map.get(params, "time_range"), 5)
    time_range_changed = new_time_range != socket.assigns.recorded_time_range

    # Check for custom date range parameter changes
    new_date_from = Map.get(params, "date_from", "")
    new_date_to = Map.get(params, "date_to", "")

    date_range_changed =
      new_date_from != socket.assigns.date_from or new_date_to != socket.assigns.date_to

    # Check for pause parameter change
    new_paused = parse_pause_param(Map.get(params, "paused"))
    pause_changed = new_paused != socket.assigns.paused

    # Check for collapsed stats parameter change
    new_stats_collapsed = parse_pause_param(Map.get(params, "stats_collapsed"))
    stats_collapsed_changed = new_stats_collapsed != socket.assigns.stats_collapsed

    # Check for collapsed filters parameter change
    new_filters_collapsed = parse_pause_param(Map.get(params, "filters_collapsed"))
    filters_collapsed_changed = new_filters_collapsed != socket.assigns.filters_collapsed

    # Check if filters actually changed to avoid infinite loops
    filters_changed = filters != socket.assigns.filters

    # Update URL params with current params
    time_range_str = if new_time_range == :custom, do: "custom", else: to_string(new_time_range)

    url_params =
      params
      |> Map.put("monitor_tab", new_tab)
      |> Map.put("time_range", time_range_str)
      |> Map.put("paused", to_string(new_paused))
      |> Map.put("stats_collapsed", to_string(new_stats_collapsed))
      |> Map.put("filters_collapsed", to_string(new_filters_collapsed))
      |> then(fn p ->
        if new_time_range == :custom do
          p
          |> Map.put("date_from", new_date_from)
          |> Map.put("date_to", new_date_to)
        else
          p
          |> Map.delete("date_from")
          |> Map.delete("date_to")
        end
      end)

    socket =
      if filters_changed do
        # Validate size filters
        filter_errors = validate_size_filters(filters)

        # Calculate date range for queries
        {from_date, to_date} =
          calculate_date_range(
            socket.assigns.recorded_time_range,
            socket.assigns.date_from,
            socket.assigns.date_to,
            socket.assigns.timezone
          )

        # Get total count
        total_count =
          count_http_exchanges_with_date_range(
            from_date,
            to_date,
            socket.assigns.current_user
          )

        # Load first page with pagination
        exchanges =
          load_http_exchanges_with_date_range(
            from_date,
            to_date,
            filters,
            socket.assigns.current_user,
            page: 1,
            per_page: socket.assigns.recorded_per_page
          )

        filtered_exchanges = apply_filters(exchanges, filters)
        active_count = count_active_filters(filters)

        # Build current_uri from params for navbar link preservation
        current_uri = build_current_uri(url_params)

        socket
        |> assign(:filters, filters)
        |> assign(:filter_form, to_form(filters))
        |> assign(:url_params, url_params)
        |> assign(:current_uri, current_uri)
        |> assign(:return_to, current_uri)
        |> assign(:expanded_rows, MapSet.new())
        |> assign(:recorded_page, 1)
        |> assign(:recorded_total_count, total_count)
        |> stream(:http_exchanges, filtered_exchanges, reset: true)
        |> assign(:displayed_count, length(filtered_exchanges))
        |> assign(:total_count, total_count)
        |> assign(:active_filter_count, active_count)
        |> assign(:filter_errors, filter_errors)
      else
        socket
      end

    socket =
      if tab_changed do
        # Update active tab, url_params, current_uri, and load data for the tab
        current_uri = build_current_uri(url_params)

        # Update StreamBuffer active streams based on new tab (T030)
        active_streams = streams_for_tab(new_tab, socket)
        ReactiveProxy.StreamBuffer.update_active_streams(self(), active_streams)

        socket
        |> assign(:active_tab, new_tab)
        |> assign(:url_params, url_params)
        |> assign(:current_uri, current_uri)
        |> assign(:return_to, current_uri)
        |> load_tab_data(new_tab)
      else
        socket
      end

    socket =
      if time_range_changed or date_range_changed do
        # Update all time_range related assigns
        time_range_str_for_ws =
          if new_time_range == :custom, do: "custom", else: to_string(new_time_range)

        updated_ws_message_filters =
          Map.put(socket.assigns.ws_message_filters, "time_range", time_range_str_for_ws)

        current_uri = build_current_uri(url_params)

        # Calculate date range for queries
        {from_date, to_date} =
          calculate_date_range(
            new_time_range,
            new_date_from,
            new_date_to,
            socket.assigns.timezone
          )

        # Get total count for HTTP exchanges with new time range
        total_count =
          count_http_exchanges_with_date_range(from_date, to_date, socket.assigns.current_user)

        # Load first page of data with new time range
        exchanges =
          load_http_exchanges_with_date_range(
            from_date,
            to_date,
            socket.assigns.filters,
            socket.assigns.current_user,
            page: 1,
            per_page: socket.assigns.recorded_per_page
          )

        filtered_exchanges = apply_filters(exchanges, socket.assigns.filters)

        # Calculate minutes for error queries (errors still use minutes-based queries)
        error_time_range_minutes =
          if new_time_range == :custom do
            {from_date, to_date} =
              calculate_date_range(
                :custom,
                new_date_from,
                new_date_to,
                socket.assigns[:timezone] || "UTC"
              )

            if from_date && to_date do
              DateTime.diff(to_date, from_date, :minute)
            else
              10080
            end
          else
            new_time_range
          end

        error_total_count =
          count_error_exchanges(
            error_time_range_minutes,
            socket.assigns.error_filters,
            socket.assigns.current_user
          )

        # Load first page of error data with new time range
        errors =
          load_error_exchanges(
            error_time_range_minutes,
            socket.assigns.error_filters,
            socket.assigns.current_user,
            page: 1,
            per_page: socket.assigns.errors_per_page
          )

        socket =
          socket
          |> assign(:time_range, new_time_range)
          |> assign(:recorded_time_range, new_time_range)
          |> assign(:date_from, new_date_from)
          |> assign(:date_to, new_date_to)
          |> assign(:rules_time_range, new_time_range)
          |> assign(:ws_time_range, new_time_range)
          |> assign(:errors_time_range, new_time_range)
          |> assign(:ws_message_filters, updated_ws_message_filters)
          |> assign(:ws_message_filter_form, to_form(updated_ws_message_filters))
          |> assign(:url_params, url_params)
          |> assign(:current_uri, current_uri)
          |> assign(:return_to, current_uri)
          |> assign(:recorded_page, 1)
          |> assign(:recorded_total_count, total_count)
          |> stream(:http_exchanges, filtered_exchanges, reset: true)
          |> assign(:displayed_count, length(filtered_exchanges))
          |> assign(:total_count, total_count)
          |> assign(:errors_page, 1)
          |> assign(:errors_total_count, error_total_count)
          |> stream(:error_exchanges, errors, reset: true)
          |> assign(:errors_displayed_count, length(errors))

        # Reload data for other tabs based on active tab
        socket =
          case socket.assigns.active_tab do
            "passthrough" ->
              # Reload passthrough stats and hosts
              if socket.assigns.current_tenant_id do
                time_range_minutes =
                  if new_time_range == :custom do
                    if from_date && to_date do
                      DateTime.diff(to_date, from_date, :minute)
                    else
                      5
                    end
                  else
                    new_time_range
                  end

                stats =
                  PassthroughStatsCollector.get_stats_for_time_range(
                    socket.assigns.current_tenant_id,
                    time_range_minutes
                  )

                send(self(), :load_hosts_data)

                socket
                |> assign(:passthrough_stats, stats)
                |> assign(:hosts_loading, true)
              else
                socket
              end

            "applied_rules" ->
              # Reload rule executions
              if socket.assigns.current_tenant_id do
                load_rule_executions(socket)
              else
                socket
              end

            "websocket" ->
              # Reload WebSocket sessions
              if socket.assigns.current_tenant_id do
                load_websocket_data(socket)
              else
                socket
              end

            "websocket_messages" ->
              # Reload WebSocket messages
              if socket.assigns.current_tenant_id do
                load_websocket_messages(
                  socket,
                  socket.assigns.ws_message_filters,
                  socket.assigns.current_user
                )
              else
                socket
              end

            _ ->
              socket
          end

        socket
      else
        socket
      end

    socket =
      if pause_changed do
        # Update pause state and notify StreamBuffer
        active_streams = streams_for_tab(socket.assigns.active_tab, socket)

        Enum.each(active_streams, fn stream_type ->
          ReactiveProxy.StreamBuffer.update_pause_state(self(), stream_type, new_paused)
        end)

        socket
        |> assign(:paused, new_paused)
        |> assign(:manually_paused, new_paused)
      else
        socket
      end

    socket =
      if stats_collapsed_changed do
        # Update collapsed stats state and current_uri
        current_uri = build_current_uri(url_params)

        socket
        |> assign(:stats_collapsed, new_stats_collapsed)
        |> assign(:url_params, url_params)
        |> assign(:current_uri, current_uri)
        |> assign(:return_to, current_uri)
      else
        socket
      end

    socket =
      if filters_collapsed_changed do
        # Update collapsed filters state and current_uri
        current_uri = build_current_uri(url_params)

        socket
        |> assign(:filters_collapsed, new_filters_collapsed)
        |> assign(:url_params, url_params)
        |> assign(:current_uri, current_uri)
        |> assign(:return_to, current_uri)
      else
        socket
      end

    # Check for error filter parameter changes
    error_filters = %{
      "host" => Map.get(params, "host", ""),
      "message" => Map.get(params, "message", ""),
      "direction" => Map.get(params, "direction", "")
    }

    error_filters_changed = error_filters != socket.assigns.error_filters

    socket =
      if error_filters_changed do
        # Update error filters and reload error data
        url_params =
          url_params
          |> Map.merge(error_filters_to_url_params(error_filters))

        current_uri = build_current_uri(url_params)

        # Count active filters
        active_count = count_active_error_filters(error_filters)

        # Calculate time_range_minutes for custom date ranges
        time_range_minutes =
          if socket.assigns.errors_time_range == :custom do
            {from_date, to_date} =
              calculate_date_range(
                :custom,
                socket.assigns[:date_from],
                socket.assigns[:date_to],
                socket.assigns[:timezone] || "UTC"
              )

            if from_date && to_date do
              DateTime.diff(to_date, from_date, :minute)
            else
              5
            end
          else
            socket.assigns.errors_time_range
          end

        # Get total count with filters
        total_count =
          count_error_exchanges(
            time_range_minutes,
            error_filters,
            socket.assigns.current_user
          )

        # Load first page with filters
        errors =
          load_error_exchanges(
            time_range_minutes,
            error_filters,
            socket.assigns.current_user,
            page: 1,
            per_page: socket.assigns.errors_per_page
          )

        socket
        |> assign(:error_filters, error_filters)
        |> assign(:error_filter_form, to_form(error_filters))
        |> assign(:errors_active_filter_count, active_count)
        |> assign(:errors_page, 1)
        |> assign(:errors_total_count, total_count)
        |> assign(:url_params, url_params)
        |> assign(:current_uri, current_uri)
        |> stream(:error_exchanges, errors, reset: true)
        |> assign(:errors_displayed_count, length(errors))
      else
        socket
      end

    # Check for applied rules filter parameter changes
    rules_filters = %{
      "rule_name" => Map.get(params, "rule_name", ""),
      "host" => Map.get(params, "host", ""),
      "method" => Map.get(params, "method", ""),
      "status" => Map.get(params, "status", "all"),
      "path" => Map.get(params, "path", "")
    }

    rules_filters_changed = rules_filters != socket.assigns.rules_filters

    socket =
      if rules_filters_changed do
        # Calculate active filter count
        active_count = count_active_rules_filters(rules_filters)

        # Update URL params (shared across tabs)
        url_params =
          url_params
          |> Map.put("rule_name", rules_filters["rule_name"])
          |> Map.put("host", rules_filters["host"])
          |> Map.put("method", rules_filters["method"])
          |> Map.put("status", rules_filters["status"])
          |> Map.put("path", rules_filters["path"])

        current_uri = build_current_uri(url_params)

        socket
        |> assign(:rules_filters, rules_filters)
        |> assign(:filter_form, to_form(rules_filters))
        |> assign(:rules_active_filter_count, active_count)
        |> assign(:rules_page, 1)
        |> assign(:url_params, url_params)
        |> assign(:current_uri, current_uri)
        |> then(fn socket ->
          # Only load data if we're on the applied_rules tab
          if socket.assigns.active_tab == "applied_rules" do
            load_rule_executions(socket)
          else
            socket
          end
        end)
      else
        socket
      end

    # Check for passthrough filter parameter changes
    passthrough_host_filter = Map.get(params, "host", "")
    passthrough_protocol_filter = Map.get(params, "protocol", "")

    # Get current filters from hosts_data
    current_hosts_data = socket.assigns.hosts_data || %{}
    current_host_filter = Map.get(current_hosts_data, :host_filter, "")
    current_protocol_filter = Map.get(current_hosts_data, :protocol_filter, "")

    passthrough_filters_changed =
      passthrough_host_filter != current_host_filter ||
        passthrough_protocol_filter != current_protocol_filter

    socket =
      if passthrough_filters_changed do
        # Update hosts_data with new filter values, preserving structure
        updated_hosts_data =
          merge_hosts_data_filters(
            current_hosts_data,
            passthrough_host_filter,
            passthrough_protocol_filter
          )

        # Update URL params
        url_params =
          url_params
          |> Map.put("host", passthrough_host_filter)
          |> Map.put("protocol", passthrough_protocol_filter)

        current_uri = build_current_uri(url_params)

        socket
        |> assign(:hosts_data, updated_hosts_data)
        |> assign(:hosts_page, 1)
        |> assign(:hosts_loading, true)
        |> assign(:url_params, url_params)
        |> assign(:current_uri, current_uri)
        |> assign(:passthrough_hosts_map, %{})
        |> stream(:passthrough_hosts, [], reset: true)
        |> then(fn socket ->
          # Only load data if we're on the passthrough tab
          if socket.assigns.active_tab == "passthrough" do
            send(self(), :load_hosts_data)
            socket
          else
            socket
          end
        end)
      else
        socket
      end

    {:noreply, socket}
  end

  @impl true
  # Clean up StreamBuffer subscription on disconnect (T032)
  def terminate(_reason, socket) do
    if connected?(socket) do
      ReactiveProxy.StreamBuffer.unsubscribe(self())
    end

    :ok
  end

  @impl true
  # Handle batched messages from StreamBuffer
  def handle_info({:stream_batch, stream_type, batch}, socket) do
    # Track dropped messages and show notification at most every 5 seconds
    socket =
      if batch.dropped > 0 do
        Logger.warning(
          "[ProxyMonitor] StreamBuffer dropped #{batch.dropped} messages for #{stream_type}"
        )

        # Get last notification time for this stream type
        last_notified_key = :"last_drop_notification_#{stream_type}"
        last_notified = Map.get(socket.assigns, last_notified_key, 0)
        now = System.system_time(:second)

        # Update UI counter immediately (every 100ms is fine for counter)
        socket = update(socket, :dropped_messages, &(&1 + batch.dropped))

        # Accumulate dropped count for notification
        dropped_total_key = :"dropped_total_#{stream_type}"
        current_dropped = Map.get(socket.assigns, dropped_total_key, 0)
        new_dropped_total = current_dropped + batch.dropped

        # Show notification at most every 600 seconds (10 minutes)
        if now - last_notified >= 600 do
          socket
          |> assign(last_notified_key, now)
          |> assign(dropped_total_key, 0)
          |> notify_error(
            "StreamBuffer dropped #{new_dropped_total} #{stream_type} messages in last minute (high load)"
          )
        else
          # Just accumulate, don't notify yet
          assign(socket, dropped_total_key, new_dropped_total)
        end
      else
        socket
      end

    # Process batch by routing to appropriate processor
    socket = process_stream_batch(socket, stream_type, batch)

    {:noreply, socket}
  end

  def handle_info({:DOWN, _ref, :process, _pid, reason}, socket) do
    Logger.error("[ProxyMonitor] StreamBuffer crashed: #{inspect(reason)} - resubscribing...")

    # Get current tenant_id
    tenant_id = socket.assigns.current_tenant.id

    tenant_id_str =
      case tenant_id do
        <<_::128>> -> Ecto.UUID.cast!(tenant_id)
        str when is_binary(str) -> str
      end

    # Build tenant-specific stream types
    tenant_streams = [
      String.to_atom("http_exchanges_tenant_#{tenant_id_str}"),
      String.to_atom("websocket_messages_tenant_#{tenant_id_str}"),
      String.to_atom("certificate_errors_tenant_#{tenant_id_str}"),
      String.to_atom("rule_executions_tenant_#{tenant_id_str}"),
      String.to_atom("passthrough_stats_tenant_#{tenant_id_str}"),
      String.to_atom("rate_limit_stats_tenant_#{tenant_id_str}")
    ]

    # Resubscribe to streams
    ReactiveProxy.StreamBuffer.subscribe(
      tenant_streams,
      self(),
      active_tab: socket.assigns.active_tab,
      paused: socket.assigns.paused
    )

    # Set up new monitor
    stream_buffer_ref = Process.monitor(ReactiveProxy.StreamBuffer)

    # Notify user
    socket =
      socket
      |> assign(:stream_buffer_ref, stream_buffer_ref)
      |> notify_info("Streaming reconnected after temporary interruption")

    {:noreply, socket}
  end

  def handle_info({:new_request, request_or_id}, socket) do
    # Update message counter for rate calculation
    socket =
      socket
      |> update(:message_count, &(&1 + 1))

    # Emit telemetry for request received
    :telemetry.execute(
      @telemetry_prefix ++ [:request_received],
      %{count: 1},
      %{paused: socket.assigns.paused, displayed_count: socket.assigns.displayed_count}
    )

    # Handle individual request - much simpler than batch processing
    if socket.assigns.paused do
      # When paused, completely ignore messages to prevent process overload
      socket = update(socket, :dropped_messages, &(&1 + 1))

      # Emit telemetry for dropped message
      :telemetry.execute(
        @telemetry_prefix ++ [:message_dropped],
        %{count: 1},
        %{reason: :paused}
      )

      {:noreply, socket}
    else
      # Only process if we're on the recorded traffic tab
      if socket.assigns.active_tab != "recorded" do
        # Not on recorded tab, ignore the message
        {:noreply, socket}
      else
        # On recorded tab - check if we're on page 1
        if socket.assigns.recorded_page != 1 do
          # Not on page 1, just track the count
          socket = update(socket, :new_messages_count, &(&1 + 1))
          {:noreply, socket}
        else
          # Process if not paused - let Phoenix streams handle size limits
          # Check if we received just an ID or a full request
          request =
            case request_or_id do
              %{id: _id, method: _} ->
                # Full request object, use as-is
                request_or_id

              %{id: id} ->
                # Just ID, fetch minimal fields for table display
                # Old format - try to get from HttpExchange
                tenant_id =
                  socket.assigns[:current_user] && socket.assigns.current_user.current_tenant_id

                actor = socket.assigns[:current_user] || :system

                opts = [
                  actor: actor,
                  authorize?: socket.assigns[:current_user] != nil
                ]

                opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

                case Ash.get(HttpExchange, id, opts) do
                  {:ok, req} -> req
                  _ -> nil
                end

              _ ->
                nil
            end

          if request do
            # Create a minimal exchange object with request data only
            # This will be replaced when the full exchange arrives
            new_exchange = %{
              id: request.id,
              method: request.method,
              url: request.url,
              requested_at: request.requested_at,
              client_ip: request.client_ip,
              # Mark that we only have request data (no response yet)
              status_code: nil,
              # Include rules_applied field from request or default to false
              rules_applied: Map.get(request, :rules_applied, false),
              applied_rule_ids: Map.get(request, :applied_rule_ids, []),
              # Include headers, query_params, and tenant_id for filtering support
              request_headers: Map.get(request, :request_headers),
              query_params: Map.get(request, :query_params),
              tenant_id: Map.get(request, :tenant_id),
              # Default to collapsed
              expanded: false
            }

            # Calculate date range for filtering
            date_range =
              calculate_date_range(
                socket.assigns.recorded_time_range,
                socket.assigns.date_from,
                socket.assigns.date_to,
                socket.assigns.timezone
              )

            passes_filter = passes_all_filters(new_exchange, socket.assigns.filters, date_range)

            require Logger

            if socket.assigns.filters["methods"] && length(socket.assigns.filters["methods"]) > 0 do
              Logger.debug(
                "Broadcast filter check: method=#{new_exchange.method}, filters=#{inspect(socket.assigns.filters["methods"])}, passes=#{passes_filter}"
              )
            end

            if passes_filter do
              socket =
                socket
                |> stream_insert(:http_exchanges, new_exchange,
                  at: 0,
                  limit: @page_size
                )
                |> update(:displayed_count, &min(&1 + 1, @page_size))
                |> update(:total_count, &(&1 + 1))
                |> assign(:last_request_id, request.id)

              {:noreply, socket}
            else
              socket =
                socket
                |> update(:total_count, &(&1 + 1))
                |> assign(:last_request_id, request.id)

              {:noreply, socket}
            end
          else
            # Request couldn't be fetched or was nil
            {:noreply, socket}
          end
        end
      end
    end
  end

  # Handler for new requests (pending - no response yet)

  # Handler for the new combined exchange message from HttpExchangeRecorder
  def handle_info({:new_exchange, temp_request_id, exchange}, socket) do
    # Update message counter
    socket = update(socket, :message_count, &(&1 + 1))

    if socket.assigns.paused do
      {:noreply, socket}
    else
      # Only process if we're on the recorded traffic tab
      if socket.assigns.active_tab != "recorded" do
        # Not on recorded tab, ignore the message
        {:noreply, socket}
      else
        # On recorded tab - check if we're on page 1
        if socket.assigns.recorded_page != 1 do
          # Not on page 1, just track the count
          socket = update(socket, :new_messages_count, &(&1 + 1))
          {:noreply, socket}
        else
          # Pass the exchange directly without conversion
          # Just add the expanded state
          updated_exchange =
            exchange
            |> Map.put(:expanded, MapSet.member?(socket.assigns.expanded_rows, temp_request_id))

          # Calculate date range for filtering
          date_range =
            calculate_date_range(
              socket.assigns.recorded_time_range,
              socket.assigns.date_from,
              socket.assigns.date_to,
              socket.assigns.timezone
            )

          if passes_all_filters(updated_exchange, socket.assigns.filters, date_range) do
            # First, remove the temporary request if it exists
            socket =
              socket
              |> stream_delete(:http_exchanges, %{id: temp_request_id})
              |> stream_insert(:http_exchanges, updated_exchange,
                at: 0,
                limit: @page_size
              )

            {:noreply, socket}
          else
            # Remove the temporary request since the complete exchange doesn't pass filters
            socket =
              socket
              |> stream_delete(:http_exchanges, %{id: temp_request_id})
              |> update(:displayed_count, &max(0, &1 - 1))

            {:noreply, socket}
          end
        end
      end
    end
  end

  def handle_info({:passthrough_stats_update, %{current: _stats, timestamp: _timestamp}}, socket) do
    # Update passthrough stats cards if we're on the passthrough tab
    if socket.assigns.active_tab == "passthrough" and socket.assigns.current_tenant_id do
      # Don't update if paused
      if socket.assigns.paused do
        {:noreply, update(socket, :pending_updates, &(&1 + 1))}
      else
        # Calculate time_range_minutes from custom dates if applicable
        time_range_minutes =
          if socket.assigns.time_range == :custom do
            {from_date, to_date} =
              calculate_date_range(
                :custom,
                socket.assigns[:date_from],
                socket.assigns[:date_to],
                socket.assigns[:timezone] || "UTC"
              )

            if from_date && to_date do
              DateTime.diff(to_date, from_date, :minute)
            else
              5
            end
          else
            socket.assigns.time_range
          end

        # Fetch stats for the selected time range (not just current minute)
        stats =
          PassthroughStatsCollector.get_stats_for_time_range(
            socket.assigns.current_tenant_id,
            time_range_minutes
          )

        socket = assign(socket, :passthrough_stats, stats)
        {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info(
        {:passthrough_host_update,
         %{host: host, stats_type: type, metrics: metrics, timestamp: timestamp}},
        socket
      ) do
    # Stream individual host updates if we're on the passthrough tab
    if socket.assigns.active_tab == "passthrough" and socket.assigns.current_tenant_id do
      # Only stream on page 1, otherwise just count
      if socket.assigns.hosts_page != 1 do
        socket = update(socket, :new_hosts_count, &(&1 + 1))
        {:noreply, socket}
      else
        # Create or update the host entry in the stream
        # Use consistent ID without type to merge all types for the same host
        host_id = "host-#{host}"

        # Get existing entry from stream if it exists
        existing =
          case socket.assigns[:passthrough_hosts_map] do
            nil -> nil
            map -> Map.get(map, host_id)
          end

        # Merge with existing data or create new entry
        host_entry =
          if existing do
            # Merge the new data with existing
            connection_count =
              if type in [:https_passthrough, :https_fallback] do
                Map.get(existing, :connection_count, 0) + Map.get(metrics, :connection_count, 0)
              else
                Map.get(existing, :connection_count, 0)
              end

            request_count =
              if type == :http_passthrough do
                Map.get(existing, :request_count, 0) + Map.get(metrics, :request_count, 0)
              else
                Map.get(existing, :request_count, 0)
              end

            %{
              id: host_id,
              host: host,
              types: Enum.uniq([type | Map.get(existing, :types, [])]),
              count: connection_count + request_count,
              connection_count: connection_count,
              request_count: request_count,
              bytes_sent: Map.get(existing, :bytes_sent, 0) + Map.get(metrics, :bytes_sent, 0),
              bytes_received:
                Map.get(existing, :bytes_received, 0) + Map.get(metrics, :bytes_received, 0),
              last_seen: timestamp,
              fallback_count:
                if(type == :https_fallback,
                  do: Map.get(existing, :fallback_count, 0) + 1,
                  else: Map.get(existing, :fallback_count, 0)
                ),
              # Would need to calculate based on total attempts
              fallback_rate: 0.0
            }
          else
            # New entry
            connection_count =
              if type in [:https_passthrough, :https_fallback],
                do: Map.get(metrics, :connection_count, 0),
                else: 0

            request_count =
              if type == :http_passthrough, do: Map.get(metrics, :request_count, 0), else: 0

            %{
              id: host_id,
              host: host,
              types: [type],
              count: connection_count + request_count,
              connection_count: connection_count,
              request_count: request_count,
              bytes_sent: Map.get(metrics, :bytes_sent, 0),
              bytes_received: Map.get(metrics, :bytes_received, 0),
              last_seen: timestamp,
              fallback_count: if(type == :https_fallback, do: 1, else: 0),
              fallback_rate: if(type == :https_fallback, do: 100.0, else: 0.0)
            }
          end

        # Update the map for tracking
        socket =
          assign(
            socket,
            :passthrough_hosts_map,
            Map.put(socket.assigns[:passthrough_hosts_map] || %{}, host_id, host_entry)
          )

        # Calculate date range for filtering
        date_range =
          calculate_date_range(
            socket.assigns.time_range,
            socket.assigns.date_from,
            socket.assigns.date_to,
            socket.assigns.timezone
          )

        # Check if host passes filters before streaming
        host_filter = Map.get(socket.assigns.hosts_data, :host_filter, "")
        protocol_filter = Map.get(socket.assigns.hosts_data, :protocol_filter, "")

        if passthrough_host_passes_filters?(host_entry, host_filter, protocol_filter, date_range) do
          socket = stream_insert(socket, :passthrough_hosts, host_entry, at: 0, limit: @page_size)
          {:noreply, socket}
        else
          {:noreply, socket}
        end
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info(:load_hosts_data, socket) do
    if socket.assigns.current_tenant_id do
      # Get current filter values from hosts_data (handle nil case)
      current_hosts_data = socket.assigns.hosts_data || %{}
      host_filter = Map.get(current_hosts_data, :host_filter, "")
      protocol_filter = Map.get(current_hosts_data, :protocol_filter, "")
      reason_filter = Map.get(current_hosts_data, :reason_filter, "")

      # Calculate date range for queries
      {from_date, to_date} =
        calculate_date_range(
          socket.assigns.time_range,
          socket.assigns[:date_from],
          socket.assigns[:date_to],
          socket.assigns[:timezone] || "UTC"
        )

      # Build opts - use from_date/to_date if available, otherwise use time_range in minutes
      opts =
        if from_date && to_date do
          [
            page: socket.assigns.hosts_page,
            per_page: socket.assigns.hosts_per_page,
            sort_by: socket.assigns.hosts_sort_by,
            sort_order: socket.assigns.hosts_sort_order,
            host_filter: host_filter,
            protocol_filter: protocol_filter,
            reason_filter: reason_filter,
            from_date: from_date,
            to_date: to_date
          ]
        else
          # Fallback to time_range in minutes
          time_range_minutes =
            if is_integer(socket.assigns.time_range), do: socket.assigns.time_range, else: 5

          [
            page: socket.assigns.hosts_page,
            per_page: socket.assigns.hosts_per_page,
            sort_by: socket.assigns.hosts_sort_by,
            sort_order: socket.assigns.hosts_sort_order,
            host_filter: host_filter,
            protocol_filter: protocol_filter,
            reason_filter: reason_filter,
            time_range: time_range_minutes
          ]
        end

      hosts_data = PassthroughStatsCollector.get_all_hosts(socket.assigns.current_tenant_id, opts)

      # Add sorting and filter info to hosts_data for display
      hosts_data =
        Map.merge(hosts_data, %{
          sort_by: socket.assigns.hosts_sort_by,
          sort_order: socket.assigns.hosts_sort_order,
          host_filter: host_filter,
          protocol_filter: protocol_filter,
          reason_filter: reason_filter
        })

      # Build the hosts map for tracking
      hosts_map =
        (hosts_data.hosts || [])
        |> Enum.map(fn host -> {host.id, host} end)
        |> Map.new()

      # Stream the hosts data
      socket =
        socket
        |> assign(:hosts_data, hosts_data)
        |> assign(:hosts_loading, false)
        |> assign(:passthrough_hosts_map, hosts_map)
        |> stream(:passthrough_hosts, hosts_data.hosts || [], reset: true)

      {:noreply, socket}
    else
      {:noreply, assign(socket, :hosts_loading, false)}
    end
  end

  def handle_info({:rule_execution, execution}, socket) do
    # IMPORTANT: Verify execution belongs to current tenant (tenant isolation)
    execution_tenant_id = normalize_tenant_id(execution.tenant_id)
    current_tenant_id = normalize_tenant_id(socket.assigns.current_tenant_id)

    # Stream rule execution updates if we're on the applied_rules tab
    if socket.assigns.active_tab == "applied_rules" and not is_nil(current_tenant_id) and
         execution_tenant_id == current_tenant_id do
      # Don't update if paused
      if socket.assigns.paused do
        {:noreply, update(socket, :pending_updates, &(&1 + 1))}
      else
        # Only stream on page 1, otherwise just count
        if socket.assigns.rules_page != 1 do
          socket = update(socket, :new_rules_count, &(&1 + 1))
          {:noreply, socket}
        else
          # Load the routing_rule relationship for proper display and filtering
          execution_with_rule =
            case ReactiveProxy.RoutingRules.get_execution(execution.id,
                   actor: %{admin: true},
                   tenant: socket.assigns.current_tenant_id,
                   load: [:routing_rule]
                 ) do
              {:ok, loaded_execution} ->
                loaded_execution

              _ ->
                # Fall back to the original execution if loading fails
                execution
            end

          # Calculate date range for filtering
          date_range =
            calculate_date_range(
              socket.assigns.rules_time_range,
              socket.assigns.date_from,
              socket.assigns.date_to,
              socket.assigns.timezone
            )

          # Check if execution passes filters before streaming
          if rule_execution_passes_filters?(
               execution_with_rule,
               socket.assigns.rules_filters,
               date_range
             ) do
            socket =
              socket
              |> stream_insert(:rule_executions, execution_with_rule, at: 0, limit: 100)

            {:noreply, socket}
          else
            {:noreply, socket}
          end
        end
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info({:websocket_session_created, session}, socket) do
    # IMPORTANT: Verify session belongs to current tenant (tenant isolation)
    session_tenant_id = normalize_tenant_id(session.tenant_id)
    current_tenant_id = normalize_tenant_id(socket.assigns.current_tenant_id)

    # Stream WebSocket session updates if we're on the websocket tab
    if socket.assigns.active_tab == "websocket" and not is_nil(current_tenant_id) and
         session_tenant_id == current_tenant_id do
      # Don't update if paused
      if socket.assigns.paused do
        {:noreply, update(socket, :pending_updates, &(&1 + 1))}
      else
        # Only stream on page 1, otherwise just count
        if socket.assigns.ws_page != 1 do
          socket = update(socket, :new_ws_sessions_count, &(&1 + 1))
          {:noreply, socket}
        else
          # Check if session is within current time range
          time_range_minutes = socket.assigns[:ws_time_range] || 5
          start_time = DateTime.add(DateTime.utc_now(), -time_range_minutes * 60, :second)

          if DateTime.compare(session.connected_at, start_time) != :lt do
            # Check if session passes filters before streaming
            if ws_session_passes_filters?(session, socket.assigns.ws_session_filters) do
              socket =
                socket
                |> stream_insert(:websocket_sessions, session, at: 0, limit: @page_size)

              {:noreply, socket}
            else
              {:noreply, socket}
            end
          else
            {:noreply, socket}
          end
        end
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info({:websocket_session_updated, session}, socket) do
    # IMPORTANT: Verify session belongs to current tenant (tenant isolation)
    session_tenant_id = normalize_tenant_id(session.tenant_id)
    current_tenant_id = normalize_tenant_id(socket.assigns.current_tenant_id)

    # Update WebSocket session if we're on the websocket tab
    if socket.assigns.active_tab == "websocket" and not is_nil(current_tenant_id) and
         session_tenant_id == current_tenant_id do
      # Don't update if paused
      if socket.assigns.paused do
        {:noreply, update(socket, :pending_updates, &(&1 + 1))}
      else
        # Only stream on page 1, otherwise just count
        if socket.assigns.ws_page != 1 do
          socket = update(socket, :new_ws_sessions_count, &(&1 + 1))
          {:noreply, socket}
        else
          # Check if session passes filters before streaming
          if ws_session_passes_filters?(session, socket.assigns.ws_session_filters) do
            socket =
              socket
              |> stream_insert(:websocket_sessions, session, limit: @page_size)

            {:noreply, socket}
          else
            {:noreply, socket}
          end
        end
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info({:websocket_message_created, message}, socket) do
    # Stream WebSocket message updates if we're on the websocket_messages tab
    if socket.assigns.active_tab == "websocket_messages" and socket.assigns.current_tenant_id do
      # Don't update if paused
      if socket.assigns.paused do
        {:noreply, update(socket, :pending_updates, &(&1 + 1))}
      else
        # Only stream on page 1, otherwise just count
        if socket.assigns.ws_messages_page != 1 do
          socket = update(socket, :new_ws_messages_count, &(&1 + 1))
          {:noreply, socket}
        else
          # Check if message matches current filters
          filters = socket.assigns.ws_message_filters

          # Calculate date range from ws_message_filters time_range
          ws_time_range = parse_time_range(filters["time_range"], 5)

          date_range =
            calculate_date_range(
              ws_time_range,
              filters["date_from"] || socket.assigns.date_from,
              filters["date_to"] || socket.assigns.date_to,
              socket.assigns.timezone
            )

          # Check if we need to filter by date range
          has_date_filter =
            case date_range do
              {from_date, to_date} when not is_nil(from_date) or not is_nil(to_date) -> true
              _ -> false
            end

          # Simple check - if filters are active, skip real-time updates
          # User can refresh to see new messages with filters applied
          if filters["direction"] == "all" and filters["message_type"] == "all" and
               (!filters["session_id"] or filters["session_id"] == "") and
               (!filters["url"] or filters["url"] == "") and
               (!filters["payload"] or filters["payload"] == "") and
               !has_date_filter do
            # IMPORTANT: Load with tenant context to verify message belongs to current tenant
            # If message belongs to different tenant, Ash.get will fail and we skip it
            case ReactiveProxy.Proxy.WebSocketMessage
                 |> Ash.get(message.id,
                   tenant: socket.assigns.current_tenant_id,
                   authorize?: false,
                   load: [:session]
                 ) do
              {:ok, message_with_session} ->
                # Message belongs to this tenant, display it
                socket =
                  socket
                  |> stream_insert(:ws_messages_stream, message_with_session,
                    at: 0,
                    limit: @page_size
                  )

                {:noreply, socket}

              {:error, _} ->
                # Message doesn't belong to this tenant or doesn't exist, skip it
                {:noreply, socket}
            end
          else
            # Filters are active, don't auto-update
            {:noreply, socket}
          end
        end
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info({:certificate_error_created, error}, socket) do
    # IMPORTANT: Verify error belongs to current tenant (tenant isolation)
    error_tenant_id = normalize_tenant_id(error.tenant_id)
    current_tenant_id = normalize_tenant_id(socket.assigns.current_tenant_id)

    if socket.assigns.active_tab == "ssl_errors" and not is_nil(current_tenant_id) and
         error_tenant_id == current_tenant_id do
      if socket.assigns.paused do
        {:noreply, update(socket, :pending_updates, &(&1 + 1))}
      else
        # Only stream on page 1, otherwise just count
        if socket.assigns.errors_page != 1 do
          socket = update(socket, :new_errors_count, &(&1 + 1))
          {:noreply, socket}
        else
          # Calculate date range for filtering
          date_range =
            calculate_date_range(
              socket.assigns.errors_time_range,
              socket.assigns.date_from,
              socket.assigns.date_to,
              socket.assigns.timezone
            )

          # Check if error passes filters before streaming
          if ssl_error_passes_filters?(error, socket.assigns.error_filters, date_range) do
            socket =
              socket
              |> stream_insert(:error_exchanges, error, at: 0, limit: @page_size)
              |> update(:errors_displayed_count, &(&1 + 1))
              |> update(:errors_total_count, &(&1 + 1))

            {:noreply, socket}
          else
            {:noreply, socket}
          end
        end
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info(:check_websocket_stream, socket) do
    Logger.info("[Debug Check] Checking WebSocket stream after 1 second")
    Logger.info("[Debug Check] Active tab: #{socket.assigns.active_tab}")
    Logger.info("[Debug Check] ws_sessions_empty: #{socket.assigns[:ws_sessions_empty]}")

    # Check if sessions are still in database
    if socket.assigns.current_tenant_id do
      sessions =
        WebSocketSession
        |> Ash.Query.sort(connected_at: :desc)
        |> Ash.Query.limit(100)
        |> Ash.read!(tenant: socket.assigns.current_tenant_id, authorize?: false)

      Logger.info("[Debug Check] Sessions in database: #{length(sessions)}")

      # If we have sessions but they're not showing, reload them
      if length(sessions) > 0 and socket.assigns[:ws_sessions_empty] == true do
        Logger.warning("[Debug Check] Sessions disappeared from UI! Reloading...")
        socket = load_websocket_data(socket)
        {:noreply, socket}
      else
        {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_info(:monitor_health, socket) do
    # Schedule next health check
    Process.send_after(self(), :monitor_health, @health_check_interval)

    # Get process info
    {:message_queue_len, queue_len} = Process.info(self(), :message_queue_len)
    {:memory, memory} = Process.info(self(), :memory)

    # Calculate message rate (messages per second)
    # This is the actual rate over the measurement period since last health check
    now = System.system_time(:millisecond)
    time_since_last_check = now - socket.assigns.last_health_check_time

    # Calculate rate based on messages received since last health check
    rate =
      if time_since_last_check > 0 do
        # Convert to messages per second (time_since_last_check is in milliseconds)
        socket.assigns.message_count * 1000.0 / time_since_last_check
      else
        0.0
      end

    # Emit telemetry
    :telemetry.execute(
      @telemetry_prefix ++ [:health],
      %{
        message_queue_len: queue_len,
        memory_bytes: memory,
        message_rate: rate,
        dropped_messages: socket.assigns.dropped_messages,
        displayed_count: socket.assigns.displayed_count
      },
      %{pid: self(), paused: socket.assigns.paused}
    )

    # Warn if queue is getting too large
    if queue_len > 1000 do
      Logger.warning("[ProxyMonitor] Message queue overflow: #{queue_len} messages pending")

      # Emit warning telemetry
      :telemetry.execute(
        @telemetry_prefix ++ [:queue_overflow],
        %{queue_length: queue_len},
        %{pid: self()}
      )
    end

    # Update rate limit stats
    tenant_id = socket.assigns.current_user && socket.assigns.current_user.current_tenant_id

    rate_limit_stats =
      if tenant_id do
        http_stats =
          ReactiveProxy.RateLimiting.RateLimitChecker.get_current_stats(tenant_id, :http)

        websocket_stats =
          ReactiveProxy.RateLimiting.RateLimitChecker.get_current_stats(tenant_id, :websocket)

        http_mode = ReactiveProxy.RateLimiting.RateLimitManager.get_mode(tenant_id, :http)

        websocket_mode =
          ReactiveProxy.RateLimiting.RateLimitManager.get_mode(tenant_id, :websocket)

        %{
          http: http_stats,
          websocket: websocket_stats,
          http_mode: http_mode,
          websocket_mode: websocket_mode
        }
      else
        socket.assigns.rate_limit_stats
      end

    # Update socket with current stats for UI display
    # Reset message count for next period measurement
    {:noreply,
     socket
     |> assign(:message_rate, rate)
     |> assign(:message_queue_len, queue_len)
     |> assign(:memory_usage, format_memory(memory))
     |> assign(:rate_limit_stats, rate_limit_stats)
     # Reset counter for next period
     |> assign(:message_count, 0)
     # Track when we last checked
     |> assign(:last_health_check_time, now)}
  end

  # Removed unused batch processing functions (process_batch_update, process_requests, process_responses)

  def handle_info({:apply_filters, _filters_from_message}, socket) do
    # Use the filters from the socket assigns, not the ones from the message
    # because the socket may have been updated multiple times during the debounce period
    apply_filters_immediately(socket, socket.assigns.filters)
  end

  def handle_info({:apply_ws_session_filters, _filters_from_message}, socket) do
    apply_ws_session_filters_immediately(socket, socket.assigns.ws_session_filters)
  end

  def handle_info({:apply_ws_message_filters, _filters_from_message}, socket) do
    apply_ws_message_filters_immediately(socket, socket.assigns.ws_message_filters)
  end

  # Removed unused buffered message processing function

  # Removed unused flush_proxy_messages function

  # Removed unused memory management function (maybe_reset_stream_for_memory)

  # Removed unused circuit breaker functions (maybe_open_circuit_breaker, maybe_close_circuit_breaker)

  # Helper function to handle auto-pause/resume based on expanded rows
  defp handle_auto_pause_resume(socket, updated_expanded_rows) do
    # Check if auto-pause is enabled in settings
    auto_pause_enabled = socket.assigns.auto_pause_enabled

    # If auto-pause is disabled, do nothing
    if not auto_pause_enabled do
      socket
    else
      has_expanded_rows = MapSet.size(updated_expanded_rows) > 0
      currently_paused = socket.assigns.paused
      manually_paused = socket.assigns.manually_paused

      cond do
        # Don't auto-resume if manually paused
        manually_paused ->
          socket

        # Auto-pause if we have expanded rows and not currently paused
        has_expanded_rows && !currently_paused ->
          socket
          |> assign(:paused, true)
          |> assign(:pending_updates, 0)

        # Auto-resume if no expanded rows and currently paused (but not manually paused)
        !has_expanded_rows && currently_paused ->
          # Calculate date range for queries
          {from_date, to_date} =
            calculate_date_range(
              socket.assigns.recorded_time_range,
              socket.assigns.date_from,
              socket.assigns.date_to,
              socket.assigns.timezone
            )

          # Refresh data when resuming
          total_count =
            count_http_exchanges_with_date_range(
              from_date,
              to_date,
              socket.assigns.current_user
            )

          exchanges =
            load_http_exchanges_with_date_range(
              from_date,
              to_date,
              socket.assigns.filters,
              socket.assigns.current_user,
              page: socket.assigns.recorded_page,
              per_page: socket.assigns.recorded_per_page
            )

          filtered_exchanges = apply_filters(exchanges, socket.assigns.filters)

          socket
          |> assign(:paused, false)
          |> assign(:pending_updates, 0)
          |> assign(:dropped_messages, 0)
          |> assign(:recorded_total_count, total_count)
          |> stream(:http_exchanges, filtered_exchanges, reset: true)
          |> assign(:displayed_count, length(filtered_exchanges))
          |> assign(:total_count, total_count)
          |> assign(:last_request_id, get_last_request_id(exchanges))

        # No change needed
        true ->
          socket
      end
    end
  end

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    Logger.info("[Tab Switch] Switching to tab: #{tab}")

    # Update URL with tab parameter - this will trigger handle_params which will:
    # 1. Update the active_tab assign
    # 2. Load data for the tab via load_tab_data
    {:noreply, push_patch(socket, to: build_monitor_path_with_tab(socket, tab))}
  end

  def handle_event("toggle_pause", _params, socket) do
    new_paused_state = !socket.assigns.paused

    # Update URL with new pause state - this will trigger handle_params which will:
    # 1. Update the paused and manually_paused assigns
    # 2. Notify StreamBuffer of the pause state change
    url_params = Map.put(socket.assigns.url_params, "paused", to_string(new_paused_state))
    path = build_current_uri(url_params)

    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("toggle_stats_panel", _params, socket) do
    # Toggle the global stats collapsed state
    new_stats_collapsed = !socket.assigns.stats_collapsed

    # Update URL with new collapsed state
    url_params =
      Map.put(socket.assigns.url_params, "stats_collapsed", to_string(new_stats_collapsed))

    path = build_current_uri(url_params)

    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("toggle_filters", _params, socket) do
    # Toggle the global filters collapsed state
    new_filters_collapsed = !socket.assigns.filters_collapsed

    # Update URL with new collapsed state
    url_params =
      Map.put(socket.assigns.url_params, "filters_collapsed", to_string(new_filters_collapsed))

    path = build_current_uri(url_params)

    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("refresh", _params, socket) do
    # Calculate date range for queries
    {from_date, to_date} =
      calculate_date_range(
        socket.assigns.recorded_time_range,
        socket.assigns.date_from,
        socket.assigns.date_to,
        socket.assigns.timezone
      )

    # Reload data with pagination
    total_count =
      count_http_exchanges_with_date_range(
        from_date,
        to_date,
        socket.assigns.current_user
      )

    exchanges =
      load_http_exchanges_with_date_range(
        from_date,
        to_date,
        socket.assigns.filters,
        socket.assigns.current_user,
        page: socket.assigns.recorded_page,
        per_page: socket.assigns.recorded_per_page
      )

    filtered_exchanges = apply_filters(exchanges, socket.assigns.filters)

    socket =
      socket
      |> assign(:last_request_id, get_last_request_id(exchanges))
      |> assign(:recorded_total_count, total_count)
      |> stream(:http_exchanges, filtered_exchanges, reset: true)
      |> assign(:displayed_count, length(filtered_exchanges))
      |> assign(:total_count, total_count)

    {:noreply, socket}
  end

  def handle_event("clear", _params, socket) do
    # Clear the display without deleting from database
    socket =
      socket
      |> stream(:http_exchanges, [], reset: true, limit: @page_size)
      |> assign(:displayed_count, 0)
      |> assign(:total_count, 0)
      |> assign(:expanded_rows, MapSet.new())

    {:noreply, socket}
  end

  def handle_event("update_filters", params, socket) do
    filters = Map.get(params, "filters", %{})

    # Cancel previous timer if it exists
    if socket.assigns.filter_timer do
      Process.cancel_timer(socket.assigns.filter_timer)
    end

    # For immediate response on checkboxes and dropdowns, apply filters right away
    # For text inputs, use a small debounce
    should_debounce = has_text_input_changes?(socket.assigns.filters, filters)

    if should_debounce do
      # Debounce text inputs by 300ms
      timer = Process.send_after(self(), {:apply_filters, filters}, 300)
      # Update the filters in the socket immediately so they're available when the timer fires
      socket =
        socket
        |> assign(:filters, filters)
        |> assign(:filter_form, to_form(filters))
        |> assign(:filter_timer, timer)

      {:noreply, socket}
    else
      # Apply filters immediately for checkboxes and dropdowns
      apply_filters_immediately(socket, filters)
    end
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
      "row_limit" => "500"
    }

    # Preserve tab and time_range parameters when clearing filters
    # Also preserve date_from/date_to if time_range is custom
    preserved_params =
      socket.assigns.url_params
      |> Map.take([
        "monitor_tab",
        "admin_tab",
        "settings_tab",
        "time_range",
        "date_from",
        "date_to"
      ])

    # Build URL with only preserved parameters (no filters or defaults)
    current_uri = build_current_uri(preserved_params)

    # Calculate date range for queries
    {from_date, to_date} =
      calculate_date_range(
        socket.assigns.recorded_time_range,
        socket.assigns.date_from,
        socket.assigns.date_to,
        socket.assigns.timezone
      )

    # Reload data without filters, reset to page 1
    total_count =
      count_http_exchanges_with_date_range(
        from_date,
        to_date,
        socket.assigns.current_user
      )

    exchanges =
      load_http_exchanges_with_date_range(
        from_date,
        to_date,
        initial_filters,
        socket.assigns.current_user,
        page: 1,
        per_page: socket.assigns.recorded_per_page
      )

    socket =
      socket
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:url_params, preserved_params)
      |> assign(:current_uri, current_uri)
      |> assign(:recorded_page, 1)
      |> assign(:recorded_total_count, total_count)
      |> stream(:http_exchanges, exchanges, reset: true)
      |> assign(:displayed_count, length(exchanges))
      |> assign(:total_count, total_count)
      |> assign(:active_filter_count, 0)
      |> assign(:filter_errors, %{})
      |> push_event("clear_filters_storage", %{})
      |> push_patch(to: current_uri, replace: true)

    {:noreply, socket}
  end

  def handle_event("update_rules_filters", params, socket) do
    filters = Map.get(params, "rules_filters", %{})

    # Calculate active filter count
    active_count = count_active_rules_filters(filters)

    # Update URL params with filter values (shared across tabs)
    url_params =
      socket.assigns.url_params
      |> Map.put("rule_name", filters["rule_name"])
      |> Map.put("host", filters["host"])
      |> Map.put("method", filters["method"])
      |> Map.put("status", filters["status"])
      |> Map.put("path", filters["path"])

    current_uri = build_current_uri(url_params)

    # Update assigns and reload data
    socket =
      socket
      |> assign(:rules_filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:rules_active_filter_count, active_count)
      |> assign(:rules_page, 1)
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> load_rule_executions()
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  def handle_event("clear_rules_filters", _params, socket) do
    initial_filters = %{
      "rule_name" => "",
      "host" => "",
      "method" => "",
      "status" => "all",
      "path" => ""
    }

    # Update URL params to clear filter values (shared across tabs)
    url_params =
      socket.assigns.url_params
      |> Map.put("rule_name", "")
      |> Map.put("host", "")
      |> Map.put("method", "")
      |> Map.put("status", "all")
      |> Map.put("path", "")

    current_uri = build_current_uri(url_params)

    socket =
      socket
      |> assign(:rules_filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:rules_active_filter_count, 0)
      |> assign(:rules_page, 1)
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> load_rule_executions()
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  def handle_event("update_ws_session_filters", params, socket) do
    filters = Map.get(params, "filters", %{})

    # Cancel previous timer if it exists
    if socket.assigns[:ws_session_filter_timer] do
      Process.cancel_timer(socket.assigns.ws_session_filter_timer)
    end

    # Check if clearing a field (should apply immediately)
    is_clearing = is_clearing_filter?(socket.assigns.ws_session_filters, filters)

    # For text inputs, use debounce (unless clearing)
    should_debounce =
      has_ws_session_text_input_changes?(socket.assigns.ws_session_filters, filters) and
        not is_clearing

    if should_debounce do
      # Debounce text inputs by 300ms
      timer = Process.send_after(self(), {:apply_ws_session_filters, filters}, 300)

      socket =
        socket
        |> assign(:ws_session_filters, filters)
        |> assign(:ws_session_filter_form, to_form(filters))
        |> assign(:ws_session_filter_timer, timer)

      {:noreply, socket}
    else
      # Apply filters immediately for dropdowns or when clearing
      apply_ws_session_filters_immediately(socket, filters)
    end
  end

  def handle_event("clear_ws_session_filters", _params, socket) do
    initial_filters = %{
      "url" => "",
      "status" => "all",
      "upstream_host" => ""
    }

    # Remove WebSocket session filter params from URL
    ws_session_filter_keys = ["url", "status", "upstream_host"]

    url_params =
      socket.assigns.url_params
      |> Enum.reject(fn {key, _value} -> key in ws_session_filter_keys end)
      |> Enum.into(%{})

    current_uri = build_current_uri(url_params)

    socket =
      socket
      |> assign(:ws_session_filters, initial_filters)
      |> assign(:ws_session_filter_form, to_form(initial_filters))
      |> assign(:ws_session_active_filter_count, 0)
      |> assign(:ws_page, 1)
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> load_websocket_data()
      |> push_patch(to: current_uri, replace: true)

    {:noreply, socket}
  end

  def handle_event("update_ws_message_filters", params, socket) do
    filters = Map.get(params, "ws_message_filters", socket.assigns.ws_message_filters)

    # Cancel previous timer if it exists
    if socket.assigns[:ws_message_filter_timer] do
      Process.cancel_timer(socket.assigns.ws_message_filter_timer)
    end

    # Check if time_range changed
    time_range_changed = filters["time_range"] != socket.assigns.ws_message_filters["time_range"]

    # If time_range in filters changed, update global time_range and URL immediately
    socket =
      if time_range_changed do
        time_range_str = filters["time_range"] || "5"

        if time_range_str == "custom" do
          # Handle custom time range
          updated_params =
            socket.assigns.url_params
            |> Map.put("time_range", "custom")
            |> Map.put("date_from", filters["date_from"] || socket.assigns.date_from)
            |> Map.put("date_to", filters["date_to"] || socket.assigns.date_to)

          current_uri = build_current_uri(updated_params)

          socket
          |> assign(:ws_time_range, :custom)
          |> assign(:date_from, filters["date_from"] || socket.assigns.date_from)
          |> assign(:date_to, filters["date_to"] || socket.assigns.date_to)
          |> assign(:url_params, updated_params)
          |> assign(:current_uri, current_uri)
          |> push_patch(to: current_uri, replace: true)
        else
          time_range = String.to_integer(time_range_str)

          # Update URL params with new time_range, clear custom date params
          updated_params =
            socket.assigns.url_params
            |> Map.put("time_range", to_string(time_range))
            |> Map.delete("date_from")
            |> Map.delete("date_to")

          current_uri = build_current_uri(updated_params)

          socket
          |> assign(:time_range, time_range)
          |> assign(:rules_time_range, time_range)
          |> assign(:ws_time_range, time_range)
          |> assign(:url_params, updated_params)
          |> assign(:current_uri, current_uri)
          |> push_patch(to: current_uri, replace: true)
        end
      else
        socket
      end

    # For text inputs, use debounce
    should_debounce =
      has_ws_message_text_input_changes?(socket.assigns.ws_message_filters, filters)

    if should_debounce do
      # Debounce text inputs by 300ms
      timer = Process.send_after(self(), {:apply_ws_message_filters, filters}, 300)

      socket =
        socket
        |> assign(:ws_message_filters, filters)
        |> assign(:ws_message_filter_form, to_form(filters))
        |> assign(:ws_message_filter_timer, timer)

      {:noreply, socket}
    else
      # Apply filters immediately for dropdowns (skip push_patch if time_range already did it)
      apply_ws_message_filters_immediately(socket, filters, not time_range_changed)
    end
  end

  def handle_event("clear_ws_message_filters", _params, socket) do
    # Use the global time_range instead of resetting it
    initial_filters = %{
      "session_id" => "",
      "url" => "",
      "direction" => "all",
      "message_type" => "all",
      "time_range" => to_string(socket.assigns.time_range),
      "payload_search" => "",
      "size_min" => "",
      "size_max" => "",
      "row_limit" => "20"
    }

    # Remove WebSocket message filter params from URL
    ws_message_filter_keys = [
      "session_id",
      "direction",
      "message_type",
      "payload",
      "size_min",
      "size_max",
      "row_limit"
    ]

    url_params =
      socket.assigns.url_params
      |> Enum.reject(fn {key, _value} -> key in ws_message_filter_keys end)
      |> Enum.into(%{})

    current_uri = build_current_uri(url_params)

    # Update filters and reload messages
    current_user = socket.assigns.current_user

    socket =
      socket
      |> assign(:ws_message_filters, initial_filters)
      |> assign(:ws_message_filter_form, to_form(initial_filters))
      |> assign(:ws_active_filter_count, 0)
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> load_websocket_messages(initial_filters, current_user)
      |> push_patch(to: current_uri, replace: true)

    {:noreply, socket}
  end

  def handle_event("collapse_row", %{"id" => row_id}, socket) do
    # Only collapse the row, don't affect selection
    expanded_rows = socket.assigns.expanded_rows
    updated_rows = MapSet.delete(expanded_rows, row_id)

    socket =
      socket
      |> assign(:expanded_rows, updated_rows)
      |> handle_auto_pause_resume(updated_rows)

    {:noreply, socket}
  end

  def handle_event("client_expanded_row", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    updated_rows = MapSet.put(expanded_rows, row_id)

    socket =
      socket
      |> assign(:expanded_rows, updated_rows)
      |> handle_auto_pause_resume(updated_rows)
      |> maybe_fetch_row_details(row_id)

    {:noreply, socket}
  end

  def handle_event("client_collapsed_row", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    updated_rows = MapSet.delete(expanded_rows, row_id)

    # Find the current exchange from the stream and update it with collapsed state
    # We need to fetch it from the database since we can't access stream contents directly
    socket =
      case get_exchange_from_db(row_id, socket.assigns[:current_user]) do
        {:ok, exchange} ->
          # Update the stream item with expanded: false
          socket
          |> stream_insert(:http_exchanges, Map.put(exchange, :expanded, false),
            limit: @page_size
          )

        _ ->
          socket
      end

    socket =
      socket
      |> assign(:expanded_rows, updated_rows)
      |> handle_auto_pause_resume(updated_rows)

    {:noreply, socket}
  end

  def handle_event("filter_hosts", params, socket) do
    Logger.debug("Filter hosts called with params: #{inspect(params)}")

    host_filter = Map.get(params, "host_filter", "")
    protocol_filter = Map.get(params, "protocol_filter", "")
    reason_filter = Map.get(params, "reason_filter", "")

    Logger.debug(
      "Filter values - host: #{inspect(host_filter)}, protocol: #{inspect(protocol_filter)}, reason: #{inspect(reason_filter)}"
    )

    # Update hosts_data with new filter values, preserving structure
    updated_hosts_data =
      merge_hosts_data_filters(
        socket.assigns.hosts_data,
        host_filter,
        protocol_filter,
        reason_filter
      )

    # Update URL params with filter values (shared across tabs)
    url_params =
      socket.assigns.url_params
      |> Map.put("host", host_filter)
      |> Map.put("protocol", protocol_filter)
      |> Map.put("reason", reason_filter)

    current_uri = build_current_uri(url_params)

    socket =
      socket
      |> assign(:hosts_data, updated_hosts_data)
      |> assign(:hosts_page, 1)
      |> assign(:hosts_loading, true)
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      # Reset stream when filtering (also clear map to prevent memory leak)
      |> assign(:passthrough_hosts_map, %{})
      |> stream(:passthrough_hosts, [], reset: true)
      |> push_patch(to: current_uri)

    send(self(), :load_hosts_data)
    {:noreply, socket}
  end

  def handle_event("sort_hosts", %{"field" => field}, socket) do
    new_sort_by = String.to_atom(field)

    new_sort_order =
      if socket.assigns.hosts_sort_by == new_sort_by do
        if socket.assigns.hosts_sort_order == :asc, do: :desc, else: :asc
      else
        :desc
      end

    socket =
      socket
      |> assign(:hosts_sort_by, new_sort_by)
      |> assign(:hosts_sort_order, new_sort_order)
      |> assign(:hosts_loading, true)
      # Reset stream when sorting changes (also clear map to prevent memory leak)
      |> assign(:passthrough_hosts_map, %{})
      |> stream(:passthrough_hosts, [], reset: true)

    send(self(), :load_hosts_data)
    {:noreply, socket}
  end

  def handle_event("change_hosts_page", %{"page" => page_str}, socket) do
    page = String.to_integer(page_str)

    socket =
      socket
      |> assign(:hosts_page, page)
      |> assign(:hosts_loading, true)
      # Reset counter when navigating to page 1
      |> then(fn socket ->
        if page == 1 do
          assign(socket, :new_hosts_count, 0)
        else
          socket
        end
      end)

    send(self(), :load_hosts_data)
    {:noreply, socket}
  end

  def handle_event("change_rules_time_range", %{"time_range" => "custom"}, socket) do
    # When custom is selected, just update the time_range assign
    # The user will then need to set date_from and date_to
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", "custom")
      |> Map.put("date_from", socket.assigns.date_from)
      |> Map.put("date_to", socket.assigns.date_to)

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:rules_time_range, :custom)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  def handle_event("change_rules_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = String.to_integer(time_range_str)

    # Update URL params with new time_range, clear custom date params
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", time_range_str)
      |> Map.delete("date_from")
      |> Map.delete("date_to")

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:time_range, time_range)
      |> assign(:rules_time_range, time_range)
      |> assign(:ws_time_range, time_range)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      # Reset to first page when changing time range
      |> assign(:rules_page, 1)
      |> load_rule_executions()
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  # Handle rules custom date range changes
  def handle_event("change_rules_date_range", %{"date_from" => date_from}, socket) do
    handle_rules_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_rules_date_range", %{"date_to" => date_to}, socket) do
    handle_rules_date_range_change(socket, socket.assigns.date_from, date_to)
  end

  defp handle_rules_date_range_change(socket, date_from, date_to) do
    # Update URL params with new dates
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", "custom")
      |> Map.put("date_from", date_from)
      |> Map.put("date_to", date_to)

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:rules_time_range, :custom)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:rules_page, 1)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> load_rule_executions()
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  def handle_event("rules_page_change", %{"page" => page_str}, socket) do
    page = String.to_integer(page_str)

    socket =
      socket
      |> assign(:rules_page, page)
      |> load_rule_executions()
      # Reset counter when navigating to page 1
      |> then(fn socket ->
        if page == 1 do
          assign(socket, :new_rules_count, 0)
        else
          socket
        end
      end)

    {:noreply, socket}
  end

  def handle_event("client_expanded_rule", %{"id" => row_id}, socket) do
    expanded_rules = socket.assigns.expanded_rules
    updated_rules = MapSet.put(expanded_rules, row_id)

    {:noreply, assign(socket, :expanded_rules, updated_rules)}
  end

  def handle_event("client_collapsed_rule", %{"id" => row_id}, socket) do
    expanded_rules = socket.assigns.expanded_rules
    updated_rules = MapSet.delete(expanded_rules, row_id)

    {:noreply, assign(socket, :expanded_rules, updated_rules)}
  end

  def handle_event("change_time_range", %{"time_range" => "custom"}, socket) do
    # When custom is selected, just update the time_range assign
    # The user will then need to set date_from and date_to
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", "custom")
      |> Map.put("date_from", socket.assigns.date_from)
      |> Map.put("date_to", socket.assigns.date_to)

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:time_range, :custom)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  def handle_event("change_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = String.to_integer(time_range_str)

    # Update URL params with new time_range, clear custom date params
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", time_range_str)
      |> Map.delete("date_from")
      |> Map.delete("date_to")

    current_uri = build_current_uri(updated_params)

    updated_socket =
      socket
      |> assign(:time_range, time_range)
      |> assign(:rules_time_range, time_range)
      |> assign(:ws_time_range, time_range)
      |> assign(:hosts_page, 1)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)

    # Reload data for new time range based on active tab
    final_socket =
      cond do
        updated_socket.assigns.active_tab == "passthrough" and
            updated_socket.assigns.current_tenant_id ->
          stats =
            PassthroughStatsCollector.get_stats_for_time_range(
              updated_socket.assigns.current_tenant_id,
              time_range
            )

          send(self(), :load_hosts_data)

          updated_socket
          |> assign(:passthrough_stats, stats)
          |> assign(:hosts_loading, true)
          |> push_patch(to: current_uri)

        updated_socket.assigns.active_tab == "websocket" ->
          updated_socket
          |> assign(:ws_page, 1)
          |> load_websocket_data()
          |> push_patch(to: current_uri)

        updated_socket.assigns.active_tab == "websocket_messages" ->
          updated_socket
          |> assign(:ws_messages_page, 1)
          |> load_websocket_messages(
            updated_socket.assigns.ws_message_filters,
            updated_socket.assigns.current_user
          )
          |> push_patch(to: current_uri)

        true ->
          updated_socket
          |> push_patch(to: current_uri)
      end

    {:noreply, final_socket}
  end

  def handle_event("change_ws_time_range", %{"time_range" => "custom"}, socket) do
    # When custom is selected, just update the time_range assign
    # The user will then need to set date_from and date_to
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", "custom")
      |> Map.put("date_from", socket.assigns.date_from)
      |> Map.put("date_to", socket.assigns.date_to)

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:ws_time_range, :custom)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  def handle_event("change_ws_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = String.to_integer(time_range_str)

    # Update URL params with new time_range, clear custom date params
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", time_range_str)
      |> Map.delete("date_from")
      |> Map.delete("date_to")

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:time_range, time_range)
      |> assign(:rules_time_range, time_range)
      |> assign(:ws_time_range, time_range)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      # Reset to first page when changing time range
      |> assign(:ws_page, 1)
      |> load_websocket_data()
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  # Handle WebSocket Sessions custom date range changes
  def handle_event("change_ws_date_range", %{"ws_date_from" => date_from}, socket) do
    handle_ws_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_ws_date_range", %{"ws_date_to" => date_to}, socket) do
    handle_ws_date_range_change(socket, socket.assigns.date_from, date_to)
  end

  defp handle_ws_date_range_change(socket, date_from, date_to) do
    # Update URL params with new dates
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", "custom")
      |> Map.put("date_from", date_from)
      |> Map.put("date_to", date_to)

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:ws_time_range, :custom)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:ws_page, 1)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> load_websocket_data()
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  def handle_event("ws_page_change", %{"page" => page_str}, socket) do
    page = String.to_integer(page_str)

    socket =
      socket
      |> assign(:ws_page, page)
      |> load_websocket_data()
      # Reset counter when navigating to page 1
      |> then(fn socket ->
        if page == 1 do
          assign(socket, :new_ws_sessions_count, 0)
        else
          socket
        end
      end)

    {:noreply, socket}
  end

  def handle_event("ws_messages_page_change", %{"page" => page_str}, socket) do
    page = String.to_integer(page_str)

    socket =
      socket
      |> assign(:ws_messages_page, page)
      |> load_websocket_messages(
        socket.assigns.ws_message_filters,
        socket.assigns.current_user
      )
      # Reset counter when navigating to page 1
      |> then(fn socket ->
        if page == 1 do
          assign(socket, :new_ws_messages_count, 0)
        else
          socket
        end
      end)

    {:noreply, socket}
  end

  def handle_event("recorded_page_change", %{"page" => page_str}, socket) do
    page = String.to_integer(page_str)

    # Calculate date range for queries
    {from_date, to_date} =
      calculate_date_range(
        socket.assigns.recorded_time_range,
        socket.assigns.date_from,
        socket.assigns.date_to,
        socket.assigns.timezone
      )

    # Load the requested page of data
    exchanges =
      load_http_exchanges_with_date_range(
        from_date,
        to_date,
        socket.assigns.filters,
        socket.assigns.current_user,
        page: page,
        per_page: socket.assigns.recorded_per_page
      )

    # Apply client-side filters if any
    filtered_exchanges = apply_filters(exchanges, socket.assigns.filters)

    socket =
      socket
      |> assign(:recorded_page, page)
      |> stream(:http_exchanges, filtered_exchanges, reset: true)
      |> assign(:displayed_count, length(filtered_exchanges))
      # Reset new messages counter when navigating to page 1
      |> then(fn socket ->
        if page == 1 do
          assign(socket, :new_messages_count, 0)
        else
          socket
        end
      end)

    {:noreply, socket}
  end

  def handle_event("errors_page_change", %{"page" => page_str}, socket) do
    page = String.to_integer(page_str)

    # Calculate time_range_minutes for custom date ranges
    time_range_minutes =
      if socket.assigns.errors_time_range == :custom do
        {from_date, to_date} =
          calculate_date_range(
            :custom,
            socket.assigns[:date_from],
            socket.assigns[:date_to],
            socket.assigns[:timezone] || "UTC"
          )

        if from_date && to_date do
          DateTime.diff(to_date, from_date, :minute)
        else
          5
        end
      else
        socket.assigns.errors_time_range
      end

    # Load the requested page of error data
    errors =
      load_error_exchanges(
        time_range_minutes,
        socket.assigns.error_filters,
        socket.assigns.current_user,
        page: page,
        per_page: socket.assigns.errors_per_page
      )

    socket =
      socket
      |> assign(:errors_page, page)
      |> stream(:error_exchanges, errors, reset: true)
      |> assign(:errors_displayed_count, length(errors))
      # Reset counter when navigating to page 1
      |> then(fn socket ->
        if page == 1 do
          assign(socket, :new_errors_count, 0)
        else
          socket
        end
      end)

    {:noreply, socket}
  end

  def handle_event("change_errors_time_range", %{"time_range" => "custom"}, socket) do
    # When custom is selected, just update the time_range assign
    # The user will then need to set date_from and date_to
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", "custom")
      |> Map.put("date_from", socket.assigns.date_from)
      |> Map.put("date_to", socket.assigns.date_to)

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:errors_time_range, :custom)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  def handle_event("change_errors_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = String.to_integer(time_range_str)

    # Update URL params with new time_range, clear custom date params
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", time_range_str)
      |> Map.delete("date_from")
      |> Map.delete("date_to")

    current_uri = build_current_uri(updated_params)

    # Get total count for the new time range
    total_count =
      count_error_exchanges(time_range, socket.assigns.error_filters, socket.assigns.current_user)

    # Load first page of data with new time range
    errors =
      load_error_exchanges(
        time_range,
        socket.assigns.error_filters,
        socket.assigns.current_user,
        page: 1,
        per_page: socket.assigns.errors_per_page
      )

    socket =
      socket
      |> assign(:errors_time_range, time_range)
      |> assign(:time_range, time_range)
      |> assign(:errors_page, 1)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> assign(:errors_total_count, total_count)
      |> stream(:error_exchanges, errors, reset: true)
      |> assign(:errors_displayed_count, length(errors))

    {:noreply, push_patch(socket, to: current_uri)}
  end

  # Handle SSL Errors custom date range changes
  def handle_event("change_errors_date_range", %{"errors_date_from" => date_from}, socket) do
    handle_errors_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_errors_date_range", %{"errors_date_to" => date_to}, socket) do
    handle_errors_date_range_change(socket, socket.assigns.date_from, date_to)
  end

  defp handle_errors_date_range_change(socket, date_from, date_to) do
    # Calculate date range for queries
    {from_date, to_date} =
      calculate_date_range(:custom, date_from, date_to, socket.assigns.timezone)

    # Convert date range to minutes for error queries (approximate)
    time_range_minutes =
      if from_date && to_date do
        DateTime.diff(to_date, from_date, :minute)
      else
        5
      end

    # Get total count for the custom time range
    total_count =
      count_error_exchanges(
        time_range_minutes,
        socket.assigns.error_filters,
        socket.assigns.current_user
      )

    # Load first page of data with custom time range
    errors =
      load_error_exchanges(
        time_range_minutes,
        socket.assigns.error_filters,
        socket.assigns.current_user,
        page: 1,
        per_page: socket.assigns.errors_per_page
      )

    # Update URL params with new dates
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", "custom")
      |> Map.put("date_from", date_from)
      |> Map.put("date_to", date_to)

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:errors_time_range, :custom)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:errors_page, 1)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> assign(:errors_total_count, total_count)
      |> stream(:error_exchanges, errors, reset: true)
      |> assign(:errors_displayed_count, length(errors))
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  def handle_event("update_error_filters", %{"error_filters" => filters}, socket) do
    # Count active filters
    active_count = count_active_error_filters(filters)

    # Calculate time_range_minutes for custom date ranges
    time_range_minutes =
      if socket.assigns.errors_time_range == :custom do
        {from_date, to_date} =
          calculate_date_range(
            :custom,
            socket.assigns[:date_from],
            socket.assigns[:date_to],
            socket.assigns[:timezone] || "UTC"
          )

        if from_date && to_date do
          DateTime.diff(to_date, from_date, :minute)
        else
          5
        end
      else
        socket.assigns.errors_time_range
      end

    # Get total count with filters
    total_count =
      count_error_exchanges(
        time_range_minutes,
        filters,
        socket.assigns.current_user
      )

    # Load first page with filters
    errors =
      load_error_exchanges(
        time_range_minutes,
        filters,
        socket.assigns.current_user,
        page: 1,
        per_page: socket.assigns.errors_per_page
      )

    # Update URL params with new filters
    # First drop existing filter keys, then merge new non-empty ones
    updated_params =
      socket.assigns.url_params
      |> Map.drop(["host", "message", "direction"])
      |> Map.merge(error_filters_to_url_params(filters))

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:error_filters, filters)
      |> assign(:error_filter_form, to_form(filters))
      |> assign(:errors_active_filter_count, active_count)
      |> assign(:errors_page, 1)
      |> assign(:errors_total_count, total_count)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> stream(:error_exchanges, errors, reset: true)
      |> assign(:errors_displayed_count, length(errors))

    {:noreply, push_patch(socket, to: current_uri)}
  end

  def handle_event("clear_error_filters", _params, socket) do
    filters = %{
      "host" => "",
      "message" => "",
      "direction" => ""
    }

    # Calculate time_range_minutes for custom date ranges
    time_range_minutes =
      if socket.assigns.errors_time_range == :custom do
        {from_date, to_date} =
          calculate_date_range(
            :custom,
            socket.assigns[:date_from],
            socket.assigns[:date_to],
            socket.assigns[:timezone] || "UTC"
          )

        if from_date && to_date do
          DateTime.diff(to_date, from_date, :minute)
        else
          5
        end
      else
        socket.assigns.errors_time_range
      end

    # Get total count without filters
    total_count =
      count_error_exchanges(
        time_range_minutes,
        filters,
        socket.assigns.current_user
      )

    # Load first page without filters
    errors =
      load_error_exchanges(
        time_range_minutes,
        filters,
        socket.assigns.current_user,
        page: 1,
        per_page: socket.assigns.errors_per_page
      )

    # Remove error filter params from URL
    updated_params =
      socket.assigns.url_params
      |> Map.drop(["host", "message", "direction"])

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:error_filters, filters)
      |> assign(:error_filter_form, to_form(filters))
      |> assign(:errors_active_filter_count, 0)
      |> assign(:errors_page, 1)
      |> assign(:errors_total_count, total_count)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> stream(:error_exchanges, errors, reset: true)
      |> assign(:errors_displayed_count, length(errors))

    {:noreply, push_patch(socket, to: current_uri)}
  end

  def handle_event("add_host_to_skip_list", %{"host" => host, "error-id" => error_id}, socket) do
    tenant_id = socket.assigns.current_tenant_id
    current_user = socket.assigns.current_user

    if !tenant_id do
      socket = notify_error(socket, "No tenant selected")
      {:noreply, socket}
    else
      # Load the tenant
      case Tenant.get_by_id(tenant_id, actor: current_user) do
        {:ok, tenant} ->
          # Get current skip list and add the new host if not already present
          current_skip_list = tenant.ssl_skip_verification_hostnames || []

          if host in current_skip_list do
            socket = notify_info(socket, "#{host} is already in the skip list")
            {:noreply, socket}
          else
            updated_skip_list = [host | current_skip_list]

            # Update the tenant
            case Tenant.update(tenant, %{ssl_skip_verification_hostnames: updated_skip_list},
                   actor: current_user
                 ) do
              {:ok, updated_tenant} ->
                # Update SettingsCache with new tenant settings
                Settings.update_tenant_settings(tenant_id, updated_tenant)

                # Optionally delete the error record since it's now in skip list
                case Ash.get(CertificateError, error_id,
                       tenant: tenant_id,
                       authorize?: current_user != nil,
                       actor: current_user || :system
                     ) do
                  {:ok, error_record} ->
                    case CertificateError.destroy(error_record,
                           authorize?: current_user != nil,
                           actor: current_user || :system
                         ) do
                      :ok ->
                        Logger.info(
                          "Deleted certificate error #{error_id} after adding #{host} to skip list"
                        )

                      {:error, reason} ->
                        Logger.warning(
                          "Failed to delete certificate error #{error_id}: #{inspect(reason)}"
                        )
                    end

                  {:error, reason} ->
                    Logger.warning(
                      "Failed to load certificate error #{error_id} for deletion: #{inspect(reason)}"
                    )
                end

                # Calculate time_range_minutes for custom date ranges
                time_range_minutes =
                  if socket.assigns.errors_time_range == :custom do
                    {from_date, to_date} =
                      calculate_date_range(
                        :custom,
                        socket.assigns[:date_from],
                        socket.assigns[:date_to],
                        socket.assigns[:timezone] || "UTC"
                      )

                    if from_date && to_date do
                      DateTime.diff(to_date, from_date, :minute)
                    else
                      5
                    end
                  else
                    socket.assigns.errors_time_range
                  end

                # Reload errors to reflect the deletion
                errors =
                  load_error_exchanges(
                    time_range_minutes,
                    socket.assigns.error_filters,
                    current_user,
                    page: socket.assigns.errors_page,
                    per_page: socket.assigns.errors_per_page
                  )

                socket =
                  socket
                  |> notify_success(
                    "Added #{host} to verification skip list and removed error from list"
                  )
                  |> stream(:error_exchanges, errors, reset: true)
                  |> assign(:errors_displayed_count, length(errors))

                {:noreply, socket}

              {:error, error} ->
                Logger.error("Failed to update tenant skip list: #{inspect(error)}")
                socket = notify_error(socket, "Failed to add host to skip list")
                {:noreply, socket}
            end
          end

        {:error, error} ->
          Logger.error("Failed to load tenant: #{inspect(error)}")
          socket = notify_error(socket, "Failed to load tenant settings")
          {:noreply, socket}
      end
    end
  end

  def handle_event("import_certificate", %{"host" => host, "error-id" => error_id}, socket) do
    tenant_id = socket.assigns.current_tenant_id
    current_user = socket.assigns.current_user

    if !tenant_id do
      socket = notify_error(socket, "No tenant selected")
      {:noreply, socket}
    else
      # Load the certificate error to get the PEM
      case Ash.get(CertificateError, error_id,
             tenant: tenant_id,
             authorize?: current_user != nil,
             actor: current_user || :system
           ) do
        {:ok, error_record} ->
          if error_record.server_certificate_pem do
            # Use CertificateExtractor to parse the certificate
            case ReactiveProxy.SSL.CertificateExtractor.extract_from_pem(
                   error_record.server_certificate_pem
                 ) do
              {:ok, cert_info} ->
                # Create UpstreamCaCertificate
                attrs = %{
                  tenant_id: tenant_id,
                  name: "#{host} CA Certificate",
                  description: "Imported from SSL error for #{host}",
                  cert_pem: error_record.server_certificate_pem,
                  subject: cert_info.subject,
                  issuer: cert_info.issuer,
                  valid_from: cert_info.valid_from,
                  valid_until: cert_info.valid_until,
                  serial_number: cert_info.serial_number,
                  fingerprint_sha256: cert_info.fingerprint_sha256,
                  key_type: cert_info.key_type,
                  key_size: cert_info.key_size
                }

                case ReactiveProxy.SSL.UpstreamCaCertificate.create(attrs, authorize?: false) do
                  {:ok, _ca_cert} ->
                    # Delete the error record
                    case CertificateError.destroy(error_record,
                           authorize?: current_user != nil,
                           actor: current_user || :system
                         ) do
                      :ok ->
                        Logger.info(
                          "Deleted certificate error #{error_id} after importing certificate"
                        )

                      {:error, reason} ->
                        Logger.warning("Failed to delete certificate error: #{inspect(reason)}")
                    end

                    # Calculate time_range_minutes for custom date ranges
                    time_range_minutes =
                      if socket.assigns.errors_time_range == :custom do
                        {from_date, to_date} =
                          calculate_date_range(
                            :custom,
                            socket.assigns[:date_from],
                            socket.assigns[:date_to],
                            socket.assigns[:timezone] || "UTC"
                          )

                        if from_date && to_date do
                          DateTime.diff(to_date, from_date, :minute)
                        else
                          5
                        end
                      else
                        socket.assigns.errors_time_range
                      end

                    # Reload errors
                    errors =
                      load_error_exchanges(
                        time_range_minutes,
                        socket.assigns.error_filters,
                        current_user,
                        page: socket.assigns.errors_page,
                        per_page: socket.assigns.errors_per_page
                      )

                    socket =
                      socket
                      |> notify_success("Certificate imported successfully for #{host}")
                      |> stream(:error_exchanges, errors, reset: true)
                      |> assign(:errors_displayed_count, length(errors))

                    {:noreply, socket}

                  {:error, error} ->
                    Logger.error("Failed to import certificate: #{inspect(error)}")
                    socket = notify_error(socket, "Failed to import certificate")
                    {:noreply, socket}
                end

              {:error, reason} ->
                Logger.error("Failed to extract certificate info: #{inspect(reason)}")
                socket = notify_error(socket, "Failed to parse certificate")
                {:noreply, socket}
            end
          else
            socket = notify_error(socket, "No certificate data available for this error")
            {:noreply, socket}
          end

        {:error, reason} ->
          Logger.error("Failed to load certificate error: #{inspect(reason)}")
          socket = notify_error(socket, "Failed to load error details")
          {:noreply, socket}
      end
    end
  end

  def handle_event(
        "extract_certificate",
        %{"host" => host, "port" => port, "error-id" => error_id},
        socket
      ) do
    tenant_id = socket.assigns.current_tenant_id
    current_user = socket.assigns.current_user

    if !tenant_id do
      socket = notify_error(socket, "No tenant selected")
      {:noreply, socket}
    else
      # Use CertificateExtractor to extract the certificate
      port_int = String.to_integer(port)

      case ReactiveProxy.SSL.CertificateExtractor.extract_from_host(host, port_int) do
        {:ok, cert_info} ->
          # Create UpstreamCaCertificate
          attrs = %{
            tenant_id: tenant_id,
            name: "#{host} CA Certificate",
            description: "Extracted from #{host}:#{port}",
            cert_pem: cert_info.pem,
            subject: cert_info.subject,
            issuer: cert_info.issuer,
            valid_from: cert_info.valid_from,
            valid_until: cert_info.valid_until,
            serial_number: cert_info.serial_number,
            fingerprint_sha256: cert_info.fingerprint_sha256,
            key_type: cert_info.key_type,
            key_size: cert_info.key_size
          }

          case ReactiveProxy.SSL.UpstreamCaCertificate.create(attrs, authorize?: false) do
            {:ok, _ca_cert} ->
              # Delete the error record
              case Ash.get(CertificateError, error_id,
                     tenant: tenant_id,
                     authorize?: current_user != nil,
                     actor: current_user || :system
                   ) do
                {:ok, error_record} ->
                  case CertificateError.destroy(error_record,
                         authorize?: current_user != nil,
                         actor: current_user || :system
                       ) do
                    :ok ->
                      Logger.info(
                        "Deleted certificate error #{error_id} after extracting certificate"
                      )

                    {:error, reason} ->
                      Logger.warning("Failed to delete certificate error: #{inspect(reason)}")
                  end

                {:error, _reason} ->
                  Logger.warning("Failed to load certificate error for deletion")
              end

              # Calculate time_range_minutes for custom date ranges
              time_range_minutes =
                if socket.assigns.errors_time_range == :custom do
                  {from_date, to_date} =
                    calculate_date_range(
                      :custom,
                      socket.assigns[:date_from],
                      socket.assigns[:date_to],
                      socket.assigns[:timezone] || "UTC"
                    )

                  if from_date && to_date do
                    DateTime.diff(to_date, from_date, :minute)
                  else
                    5
                  end
                else
                  socket.assigns.errors_time_range
                end

              # Reload errors
              errors =
                load_error_exchanges(
                  time_range_minutes,
                  socket.assigns.error_filters,
                  current_user,
                  page: socket.assigns.errors_page,
                  per_page: socket.assigns.errors_per_page
                )

              socket =
                socket
                |> notify_success("Certificate extracted and imported successfully for #{host}")
                |> stream(:error_exchanges, errors, reset: true)
                |> assign(:errors_displayed_count, length(errors))

              {:noreply, socket}

            {:error, error} ->
              Logger.error("Failed to import extracted certificate: #{inspect(error)}")
              socket = notify_error(socket, "Failed to import certificate")
              {:noreply, socket}
          end

        {:error, reason} ->
          Logger.error("Failed to extract certificate from #{host}:#{port}: #{inspect(reason)}")
          socket = notify_error(socket, "Failed to extract certificate from host: #{reason}")
          {:noreply, socket}
      end
    end
  end

  def handle_event("change_recorded_time_range", %{"time_range" => "custom"}, socket) do
    # When switching to custom range, preserve existing date_from/date_to or use defaults
    date_from = socket.assigns.date_from
    date_to = socket.assigns.date_to

    # If no custom dates set, use last hour as default
    {date_from, date_to} =
      if date_from == "" or date_to == "" do
        now = DateTime.utc_now()
        from = DateTime.add(now, -60, :minute)
        {format_datetime_local(from), format_datetime_local(now)}
      else
        {date_from, date_to}
      end

    # Calculate date range for queries
    {from_date, to_date} =
      calculate_date_range(:custom, date_from, date_to, socket.assigns.timezone)

    # Get total count for the new time range
    total_count =
      count_http_exchanges_with_date_range(from_date, to_date, socket.assigns.current_user)

    # Load first page of data with new time range
    exchanges =
      load_http_exchanges_with_date_range(
        from_date,
        to_date,
        socket.assigns.filters,
        socket.assigns.current_user,
        page: 1,
        per_page: socket.assigns.recorded_per_page
      )

    # Apply client-side filters if any
    filtered_exchanges = apply_filters(exchanges, socket.assigns.filters)

    # Update URL params with new time_range and dates
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", "custom")
      |> Map.put("date_from", date_from)
      |> Map.put("date_to", date_to)

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:recorded_time_range, :custom)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:recorded_page, 1)
      |> assign(:recorded_total_count, total_count)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> stream(:http_exchanges, filtered_exchanges, reset: true)
      |> assign(:displayed_count, length(filtered_exchanges))
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  def handle_event("change_recorded_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = String.to_integer(time_range_str)

    # Calculate date range for queries
    {from_date, to_date} = calculate_date_range(time_range, "", "", socket.assigns.timezone)

    # Get total count for the new time range
    total_count =
      count_http_exchanges_with_date_range(from_date, to_date, socket.assigns.current_user)

    # Load first page of data with new time range
    exchanges =
      load_http_exchanges_with_date_range(
        from_date,
        to_date,
        socket.assigns.filters,
        socket.assigns.current_user,
        page: 1,
        per_page: socket.assigns.recorded_per_page
      )

    # Apply client-side filters if any
    filtered_exchanges = apply_filters(exchanges, socket.assigns.filters)

    # Update URL params with new time_range (clear date params)
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", time_range_str)
      |> Map.delete("date_from")
      |> Map.delete("date_to")

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:recorded_time_range, time_range)
      |> assign(:date_from, "")
      |> assign(:date_to, "")
      |> assign(:recorded_page, 1)
      |> assign(:recorded_total_count, total_count)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> stream(:http_exchanges, filtered_exchanges, reset: true)
      |> assign(:displayed_count, length(filtered_exchanges))
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  def handle_event("change_date_range", %{"date_from" => date_from}, socket) do
    handle_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_date_range", %{"date_to" => date_to}, socket) do
    handle_date_range_change(socket, socket.assigns.date_from, date_to)
  end

  defp handle_date_range_change(socket, date_from, date_to) do
    # Calculate date range for queries
    {from_date, to_date} =
      calculate_date_range(:custom, date_from, date_to, socket.assigns.timezone)

    # Get total count for the new time range
    total_count =
      count_http_exchanges_with_date_range(from_date, to_date, socket.assigns.current_user)

    # Load first page of data with new time range
    exchanges =
      load_http_exchanges_with_date_range(
        from_date,
        to_date,
        socket.assigns.filters,
        socket.assigns.current_user,
        page: 1,
        per_page: socket.assigns.recorded_per_page
      )

    # Apply client-side filters if any
    filtered_exchanges = apply_filters(exchanges, socket.assigns.filters)

    # Update URL params with new dates
    updated_params =
      socket.assigns.url_params
      |> Map.put("date_from", date_from)
      |> Map.put("date_to", date_to)

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:recorded_page, 1)
      |> assign(:recorded_total_count, total_count)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> stream(:http_exchanges, filtered_exchanges, reset: true)
      |> assign(:displayed_count, length(filtered_exchanges))
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  # Format DateTime for datetime-local input (YYYY-MM-DDTHH:MM format)
  defp format_datetime_local(datetime) do
    datetime
    |> DateTime.to_naive()
    |> NaiveDateTime.truncate(:second)
    |> NaiveDateTime.to_iso8601()
    |> String.slice(0, 16)
  end

  # Handle passthrough custom date range changes
  def handle_event("change_passthrough_date_range", %{"date_from" => date_from}, socket) do
    handle_passthrough_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_passthrough_date_range", %{"date_to" => date_to}, socket) do
    handle_passthrough_date_range_change(socket, socket.assigns.date_from, date_to)
  end

  defp handle_passthrough_date_range_change(socket, date_from, date_to) do
    # Calculate date range for queries
    {from_date, to_date} =
      calculate_date_range(:custom, date_from, date_to, socket.assigns.timezone)

    # Convert date range to minutes for passthrough stats (approximate)
    time_range_minutes =
      if from_date && to_date do
        DateTime.diff(to_date, from_date, :minute)
      else
        5
      end

    # Get stats for the custom time range
    stats =
      if socket.assigns.current_tenant_id do
        PassthroughStatsCollector.get_stats_for_time_range(
          socket.assigns.current_tenant_id,
          time_range_minutes
        )
      else
        socket.assigns.passthrough_stats
      end

    # Update URL params with new dates
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", "custom")
      |> Map.put("date_from", date_from)
      |> Map.put("date_to", date_to)

    current_uri = build_current_uri(updated_params)

    socket =
      socket
      |> assign(:time_range, :custom)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:passthrough_stats, stats)
      |> assign(:hosts_page, 1)
      |> assign(:hosts_loading, true)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> push_patch(to: current_uri)

    # Trigger hosts data reload
    send(self(), :load_hosts_data)

    {:noreply, socket}
  end

  def handle_event("clear_passthrough_filters", _params, socket) do
    # Clear filter values in hosts_data, preserving structure
    updated_hosts_data =
      merge_hosts_data_filters(socket.assigns.hosts_data, "", "")

    # Update URL params to clear filter values
    url_params =
      socket.assigns.url_params
      |> Map.put("host", "")
      |> Map.put("protocol", "")

    current_uri = build_current_uri(url_params)

    socket =
      socket
      |> assign(:hosts_data, updated_hosts_data)
      |> assign(:hosts_page, 1)
      |> assign(:hosts_loading, true)
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> assign(:passthrough_hosts_map, %{})
      |> stream(:passthrough_hosts, [], reset: true)
      |> push_patch(to: current_uri)

    send(self(), :load_hosts_data)
    {:noreply, socket}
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

      if current_user && current_user.current_tenant_id do
        # Get tenant settings
        case ReactiveProxy.Accounts.Tenant.get_by_id(%{id: current_user.current_tenant_id},
               actor: current_user
             ) do
          {:ok, tenant} ->
            current_hosts = tenant.ignored_hosts || []

            # Check if host is already in the list
            if host in current_hosts do
              socket =
                socket
                |> notify_info("Host #{host} is already in the ignore list")
                |> push_event("notification", %{
                  type: "info",
                  message: "Host #{host} is already in the ignore list"
                })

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

                  socket =
                    socket
                    |> notify_success("Added #{host} to ignore list")
                    |> push_event("notification", %{
                      type: "success",
                      message:
                        "Successfully added #{host} to ignore list. Future requests will be passed through without interception."
                    })

                  {:noreply, socket}

                {:error, _error} ->
                  socket =
                    socket
                    |> notify_error("Failed to update ignore list")
                    |> push_event("notification", %{
                      type: "error",
                      message: "Failed to update ignore list. Please try again."
                    })

                  {:noreply, socket}
              end
            end

          {:error, _} ->
            socket =
              socket
              |> notify_error("Failed to load tenant settings")
              |> push_event("notification", %{
                type: "error",
                message: "Failed to load tenant settings. Please try again."
              })

            {:noreply, socket}
        end
      else
        # All users must be assigned to a tenant
        socket =
          socket
          |> notify_error("No tenant assigned")
          |> push_event("notification", %{
            type: "error",
            message:
              "You must be assigned to a tenant to use this feature. Please contact your administrator."
          })

        {:noreply, socket}
      end
    else
      socket =
        socket
        |> notify_error("Could not extract host from URL")
        |> push_event("notification", %{
          type: "error",
          message: "Could not extract host from URL"
        })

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

      if current_user && current_user.current_tenant_id do
        # Get tenant settings
        case ReactiveProxy.Accounts.Tenant.get_by_id(%{id: current_user.current_tenant_id},
               actor: current_user
             ) do
          {:ok, tenant} ->
            current_hosts = tenant.ignored_hosts || []

            # Check if domain is already in the list
            if domain in current_hosts do
              socket =
                socket
                |> notify_info("Domain #{domain} is already in the ignore list")
                |> push_event("notification", %{
                  type: "info",
                  message: "Domain #{domain} is already in the ignore list"
                })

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

                  socket =
                    socket
                    |> notify_success("Added domain #{domain} to ignore list")
                    |> push_event("notification", %{
                      type: "success",
                      message:
                        "Successfully added #{domain} to ignore list. All subdomains will be passed through without interception."
                    })

                  {:noreply, socket}

                {:error, _error} ->
                  socket =
                    socket
                    |> notify_error("Failed to update ignore list")
                    |> push_event("notification", %{
                      type: "error",
                      message: "Failed to update ignore list. Please try again."
                    })

                  {:noreply, socket}
              end
            end

          {:error, _} ->
            socket =
              socket
              |> notify_error("Failed to load tenant settings")
              |> push_event("notification", %{
                type: "error",
                message: "Failed to load tenant settings. Please try again."
              })

            {:noreply, socket}
        end
      else
        # All users must be assigned to a tenant
        socket =
          socket
          |> notify_error("No tenant assigned")
          |> push_event("notification", %{
            type: "error",
            message:
              "You must be assigned to a tenant to use this feature. Please contact your administrator."
          })

        {:noreply, socket}
      end
    else
      socket =
        socket
        |> notify_error("Could not extract domain from URL")
        |> push_event("notification", %{
          type: "error",
          message: "Could not extract domain from URL"
        })

      {:noreply, socket}
    end
  end

  def handle_event("skip_ssl_verification_host", %{"url" => url}, socket) do
    # Extract host from URL
    host =
      case URI.parse(url) do
        %URI{host: nil} -> nil
        %URI{host: host} -> host
      end

    if host do
      current_user = socket.assigns[:current_user]

      if current_user && current_user.current_tenant_id do
        # Get tenant settings
        case ReactiveProxy.Accounts.Tenant.get_by_id(%{id: current_user.current_tenant_id},
               actor: current_user
             ) do
          {:ok, tenant} ->
            current_hostnames = tenant.ssl_skip_verification_hostnames || []

            # Check if host is already in the list
            if host in current_hostnames do
              socket =
                socket
                |> notify_info("Host #{host} already skips SSL verification")
                |> push_event("notification", %{
                  type: "info",
                  message: "Host #{host} already skips SSL verification"
                })

              {:noreply, socket}
            else
              # Add the new host to the skip list
              updated_hostnames = [host | current_hostnames]

              case ReactiveProxy.Accounts.Tenant.update(
                     tenant,
                     %{ssl_skip_verification_hostnames: updated_hostnames},
                     actor: current_user
                   ) do
                {:ok, updated_tenant} ->
                  # Update SettingsCache with new tenant settings
                  # This updates the shared cache that all processes use
                  Settings.update_tenant_settings(tenant.id, updated_tenant)

                  socket =
                    socket
                    |> notify_success("Added #{host} to SSL skip verification list")
                    |> push_event("notification", %{
                      type: "success",
                      message:
                        "Successfully added #{host} to SSL skip verification list. SSL certificates for this host will no longer be verified."
                    })

                  {:noreply, socket}

                {:error, error} ->
                  Logger.error("Failed to update SSL skip verification list: #{inspect(error)}")

                  socket =
                    socket
                    |> notify_error("Failed to update SSL skip verification list")
                    |> push_event("notification", %{
                      type: "error",
                      message: "Failed to update SSL skip verification list. Please try again."
                    })

                  {:noreply, socket}
              end
            end

          {:error, reason} ->
            Logger.error("Failed to load tenant settings: #{inspect(reason)}")

            socket =
              socket
              |> notify_error("Failed to load tenant settings")
              |> push_event("notification", %{
                type: "error",
                message: "Failed to load tenant settings. Please try again."
              })

            {:noreply, socket}
        end
      else
        socket =
          socket
          |> notify_error("SSL configuration requires tenant context")
          |> push_event("notification", %{
            type: "error",
            message: "SSL configuration is only available for tenants"
          })

        {:noreply, socket}
      end
    else
      socket =
        socket
        |> notify_error("Could not extract host from URL")
        |> push_event("notification", %{
          type: "error",
          message: "Could not extract host from URL"
        })

      {:noreply, socket}
    end
  end

  def handle_event("skip_ssl_verification_domain", %{"url" => url}, socket) do
    # Extract the top-level domain from the URL
    domain =
      case URI.parse(url) do
        %URI{host: nil} -> nil
        %URI{host: host} -> extract_top_domain(host)
      end

    if domain do
      current_user = socket.assigns[:current_user]

      if current_user && current_user.current_tenant_id do
        # Get tenant settings
        case ReactiveProxy.Accounts.Tenant.get_by_id(%{id: current_user.current_tenant_id},
               actor: current_user
             ) do
          {:ok, tenant} ->
            current_hostnames = tenant.ssl_skip_verification_hostnames || []

            # Use wildcard pattern for domain
            pattern = "*.#{domain}"

            # Check if pattern is already in the list
            if pattern in current_hostnames do
              socket =
                socket
                |> notify_info("Domain #{domain} already skips SSL verification")
                |> push_event("notification", %{
                  type: "info",
                  message: "Domain #{domain} already skips SSL verification"
                })

              {:noreply, socket}
            else
              # Add the wildcard pattern to the skip list
              updated_hostnames = [pattern | current_hostnames]

              case ReactiveProxy.Accounts.Tenant.update(
                     tenant,
                     %{ssl_skip_verification_hostnames: updated_hostnames},
                     actor: current_user
                   ) do
                {:ok, updated_tenant} ->
                  # Update SettingsCache with new tenant settings
                  # This updates the shared cache that all processes use
                  Settings.update_tenant_settings(tenant.id, updated_tenant)

                  socket =
                    socket
                    |> notify_success("Added domain #{domain} to SSL skip verification list")
                    |> push_event("notification", %{
                      type: "success",
                      message:
                        "Successfully added domain #{domain} to SSL skip verification list. All subdomains will skip SSL verification."
                    })

                  {:noreply, socket}

                {:error, error} ->
                  Logger.error("Failed to update SSL skip verification list: #{inspect(error)}")

                  socket =
                    socket
                    |> notify_error("Failed to update SSL skip verification list")
                    |> push_event("notification", %{
                      type: "error",
                      message: "Failed to update SSL skip verification list. Please try again."
                    })

                  {:noreply, socket}
              end
            end

          {:error, reason} ->
            Logger.error("Failed to load tenant settings: #{inspect(reason)}")

            socket =
              socket
              |> notify_error("Failed to load tenant settings")
              |> push_event("notification", %{
                type: "error",
                message: "Failed to load tenant settings. Please try again."
              })

            {:noreply, socket}
        end
      else
        socket =
          socket
          |> notify_error("SSL configuration requires tenant context")
          |> push_event("notification", %{
            type: "error",
            message: "SSL configuration is only available for tenants"
          })

        {:noreply, socket}
      end
    else
      socket =
        socket
        |> notify_error("Could not extract domain from URL")
        |> push_event("notification", %{
          type: "error",
          message: "Could not extract domain from URL"
        })

      {:noreply, socket}
    end
  end

  def handle_event("record_passthrough_host", %{"host" => host}, socket) do
    if host do
      current_user = socket.assigns[:current_user]

      if current_user && current_user.current_tenant_id do
        case ReactiveProxy.Accounts.Tenant.get_by_id(%{id: current_user.current_tenant_id},
               actor: current_user
             ) do
          {:ok, tenant} ->
            current_hosts = tenant.recorded_hosts || []

            if host in current_hosts do
              socket =
                socket
                |> notify_info("Host #{host} is already in the recorded list")
                |> push_event("notification", %{
                  type: "info",
                  message: "Host #{host} is already in the recorded list"
                })

              {:noreply, socket}
            else
              updated_hosts = [host | current_hosts]

              case ReactiveProxy.Accounts.Tenant.update(tenant, %{recorded_hosts: updated_hosts},
                     actor: current_user
                   ) do
                {:ok, updated_tenant} ->
                  Settings.update_tenant_settings(tenant.id, updated_tenant)

                  socket =
                    socket
                    |> notify_success("Added #{host} to recorded hosts")
                    |> push_event("notification", %{
                      type: "success",
                      message:
                        "Successfully added #{host} to recorded hosts. This host will now be recorded."
                    })

                  {:noreply, socket}

                {:error, _error} ->
                  socket =
                    socket
                    |> notify_error("Failed to update recorded hosts")
                    |> push_event("notification", %{
                      type: "error",
                      message: "Failed to update recorded hosts. Please try again."
                    })

                  {:noreply, socket}
              end
            end

          {:error, _} ->
            socket =
              socket
              |> notify_error("Failed to load tenant settings")
              |> push_event("notification", %{
                type: "error",
                message: "Failed to load tenant settings. Please try again."
              })

            {:noreply, socket}
        end
      else
        socket =
          socket
          |> notify_error("No tenant found")
          |> push_event("notification", %{
            type: "error",
            message: "No tenant found. Please contact support."
          })

        {:noreply, socket}
      end
    else
      socket =
        socket
        |> notify_error("Invalid host")
        |> push_event("notification", %{
          type: "error",
          message: "Invalid host"
        })

      {:noreply, socket}
    end
  end

  def handle_event("record_passthrough_domain", %{"host" => host}, socket) do
    domain = if host, do: extract_top_domain(host), else: nil

    if domain do
      current_user = socket.assigns[:current_user]

      if current_user && current_user.current_tenant_id do
        case ReactiveProxy.Accounts.Tenant.get_by_id(%{id: current_user.current_tenant_id},
               actor: current_user
             ) do
          {:ok, tenant} ->
            current_hosts = tenant.recorded_hosts || []

            if domain in current_hosts do
              socket =
                socket
                |> notify_info("Domain #{domain} is already in the recorded list")
                |> push_event("notification", %{
                  type: "info",
                  message: "Domain #{domain} is already in the recorded list"
                })

              {:noreply, socket}
            else
              updated_hosts = [domain | current_hosts]

              case ReactiveProxy.Accounts.Tenant.update(tenant, %{recorded_hosts: updated_hosts},
                     actor: current_user
                   ) do
                {:ok, updated_tenant} ->
                  Settings.update_tenant_settings(tenant.id, updated_tenant)

                  socket =
                    socket
                    |> notify_success("Added domain #{domain} to recorded hosts")
                    |> push_event("notification", %{
                      type: "success",
                      message:
                        "Successfully added #{domain} to recorded hosts. All subdomains will now be recorded."
                    })

                  {:noreply, socket}

                {:error, _error} ->
                  socket =
                    socket
                    |> notify_error("Failed to update recorded hosts")
                    |> push_event("notification", %{
                      type: "error",
                      message: "Failed to update recorded hosts. Please try again."
                    })

                  {:noreply, socket}
              end
            end

          {:error, _} ->
            socket =
              socket
              |> notify_error("Failed to load tenant settings")
              |> push_event("notification", %{
                type: "error",
                message: "Failed to load tenant settings. Please try again."
              })

            {:noreply, socket}
        end
      else
        socket =
          socket
          |> notify_error("No tenant found")
          |> push_event("notification", %{
            type: "error",
            message: "No tenant found. Please contact support."
          })

        {:noreply, socket}
      end
    else
      socket =
        socket
        |> notify_error("Could not extract domain from host")
        |> push_event("notification", %{
          type: "error",
          message: "Could not extract domain from host"
        })

      {:noreply, socket}
    end
  end

  def handle_event("download_body", %{"record-id" => record_id, "type" => type}, socket) do
    # Find the record directly from database since streams don't maintain full data
    record = find_record_by_id_and_type_from_db(record_id, type, socket.assigns[:current_user])

    case record do
      nil ->
        # Record not found, just return noreply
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

  # Handle create_mock - creates a test with type :mock
  def handle_event("create_mock", %{"request_id" => request_id}, socket) do
    handle_create_test(request_id, :mock, socket)
  end

  # Handle create_assertion - creates a test with type :assert
  def handle_event("create_assertion", %{"request_id" => request_id}, socket) do
    handle_create_test(request_id, :assert, socket)
  end

  def handle_event("show_raw_body", params, socket) do
    # Handle both old hyphenated and new underscore formats
    body_id = params["body_id"] || params["body-id"]

    # Simply push event to restore raw content
    event_payload = %{
      "body_id" => body_id,
      "is_prettified" => false
    }

    socket = push_event(socket, "update_body_display", event_payload)

    {:noreply, socket}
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

  def handle_event("expand_nested_json", params, socket) do
    # Handle both old hyphenated and new underscore formats
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]
    record_type = params["record_type"] || params["record-type"]

    # Extract body_type from body_id for HTTP exchanges
    body_type =
      cond do
        String.contains?(body_id || "", "request") -> "request"
        String.contains?(body_id || "", "response") -> "response"
        true -> nil
      end

    # Find the record to get the full content
    record =
      find_record_by_id_and_type_from_db(record_id, record_type, socket.assigns[:current_user])

    case record do
      nil ->
        {:noreply, socket}

      _ ->
        # Get the displayable content - handle WebSocket messages differently
        content =
          if record_type == "websocket_message" do
            payload =
              cond do
                record.payload_text -> record.payload_text
                record.payload_binary -> record.payload_binary
                true -> record.payload_preview || ""
              end

            {:ok, :text, payload}
          else
            ReactiveProxy.DataMasker.get_displayable_body_content(
              record,
              socket.assigns.current_user.current_tenant_id,
              body_type
            )
          end

        case content do
          {:ok, :text, text_content} ->
            # Try to prettify with nested expansion
            case JsonFormatter.prettify_json_with_nested(text_content, true) do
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

  def handle_event("prettify_body", params, socket) do
    # Handle both formats
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]
    record_type = params["record_type"] || params["record-type"]

    # Extract body_type from body_id (e.g., "body-request-..." -> "request")
    body_type =
      cond do
        String.contains?(body_id || "", "request") -> "request"
        String.contains?(body_id || "", "response") -> "response"
        true -> nil
      end

    # Check if content has nested JSON for the expand button
    has_nested =
      case find_record_by_id_and_type_from_db(
             record_id,
             record_type,
             socket.assigns[:current_user]
           ) do
        nil ->
          # Record lookup failed, don't make assumptions
          nil

        record ->
          # Handle WebSocket messages differently
          content =
            if record_type == "websocket_message" do
              payload =
                cond do
                  record.payload_text -> record.payload_text
                  record.payload_binary -> record.payload_binary
                  true -> record.payload_preview || ""
                end

              {:ok, :text, payload}
            else
              ReactiveProxy.DataMasker.get_displayable_body_content(
                record,
                socket.assigns.current_user.current_tenant_id,
                body_type
              )
            end

          case content do
            {:ok, :text, text_content} ->
              case Jason.decode(text_content) do
                {:ok, json} -> JsonFormatter.has_nested_json?(json)
                _ -> false
              end

            # Can't determine
            _ ->
              nil
          end
      end

    # Toggle back to prettified state with nested detection
    event_payload =
      if is_nil(has_nested) do
        # Don't include has_nested if we couldn't determine it
        %{
          "body_id" => body_id,
          "is_prettified" => true
        }
      else
        %{
          "body_id" => body_id,
          "is_prettified" => true,
          "has_nested" => has_nested
        }
      end

    socket = push_event(socket, "update_body_display", event_payload)

    {:noreply, socket}
  end

  # Handle both param formats (hyphen and underscore) for compatibility
  def handle_event("view_ws_messages", params, socket) do
    session_id = params["session-id"] || params["session_id"]

    # Instead of opening a modal, navigate to the websocket_messages tab with session filter
    Logger.info("[View Messages] Navigating to websocket_messages tab for session: #{session_id}")

    # Update filters to show only this session's messages
    filters = Map.put(socket.assigns.ws_message_filters, "session_id", session_id)

    # Load messages with the session filter
    current_user = socket.assigns.current_user

    socket =
      socket
      |> assign(:active_tab, "websocket_messages")
      |> assign(:ws_message_filters, filters)
      |> assign(:ws_message_filter_form, to_form(filters))
      |> load_websocket_messages(filters, current_user)

    {:noreply, socket}
  end

  def handle_event("extract_cert_from_exchange", %{"exchange_id" => exchange_id}, socket) do
    # Get the exchange to extract host and port
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.current_tenant_id

    case Ash.get(ReactiveProxy.Proxy.HttpExchange, exchange_id,
           actor: current_user,
           tenant: tenant_id
         ) do
      {:ok, exchange} ->
        # Parse the URL to extract host and port
        case URI.parse(exchange.url) do
          %URI{host: host, port: port, scheme: scheme} when not is_nil(host) ->
            # Use default ports if not specified
            port = port || if scheme == "https", do: 443, else: 80

            # Redirect to tenant settings with host:port pre-filled
            tenant_id = current_user.current_tenant_id

            redirect_url =
              "/tenants/#{tenant_id}?tenants_tab=ssl_verification&extract_host=#{host}&extract_port=#{port}"

            {:noreply,
             socket
             |> put_flash(:info, "Redirecting to extract certificate from #{host}:#{port}")
             |> redirect(to: redirect_url)}

          _ ->
            {:noreply,
             socket
             |> put_flash(:error, "Could not extract host from URL")
             |> push_event("notification", %{
               type: "error",
               message: "Could not extract host from URL"
             })}
        end

      {:error, _} ->
        {:noreply,
         socket
         |> put_flash(:error, "Could not find exchange")
         |> push_event("notification", %{type: "error", message: "Could not find exchange"})}
    end
  end

  # Convert headers map to structured list with auto_managed flags
  # Auto-managed/illegal headers are included but disabled and cannot be enabled
  defp convert_headers_to_structured_list(headers) when is_map(headers) do
    # List of headers that should not be manually managed
    illegal_headers = [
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

    headers
    |> Enum.with_index()
    |> Enum.map(fn {{name, value}, idx} ->
      is_illegal = String.downcase(name) in illegal_headers

      {Integer.to_string(idx),
       %{
         "name" => name,
         "value" => value,
         # Illegal headers are disabled by default
         "enabled" => !is_illegal,
         "auto_managed" => is_illegal
       }}
    end)
    |> Map.new()
  end

  defp convert_headers_to_structured_list(_headers), do: %{}

  defp handle_create_test(request_id, test_type, socket) when test_type in [:mock, :assert] do
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    # Load the exchange with all its data
    case ReactiveProxy.Proxy.HttpExchange
         |> Ash.get(request_id, actor: current_user, tenant: tenant_id) do
      {:ok, exchange} ->
        # Check if the exchange has a response (status_code present)
        if exchange.status_code do
          # Create test from exchange data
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

          test_params = %{
            tenant_id: tenant_id,
            name: test_name,
            description: "Created from request #{exchange.id}",
            enabled: true,
            type: test_type,
            priority: 100,
            # Start with no conditions, we'll add them after creation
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
            response_headers: convert_headers_to_structured_list(exchange.response_headers),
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
              # Build conditions: method + URL + mock-id header (for mocks) + any reactive-proxy-* headers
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
              base_conditions =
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

              # Add header conditions for any reactive-proxy-* headers
              request_headers = exchange.request_headers || %{}

              # Determine starting index for reactive headers
              starting_index = if test_type == :mock, do: 3, else: 2

              reactive_headers =
                request_headers
                |> Enum.filter(fn {key, _value} ->
                  String.downcase(key) |> String.starts_with?("reactive-proxy-")
                end)
                |> Enum.with_index(starting_index)
                |> Enum.map(fn {{key, value}, index} ->
                  {Integer.to_string(index),
                   %{
                     "type" => "header",
                     "field" => key,
                     "operator" => "equals",
                     "value" => value
                   }}
                end)
                |> Map.new()

              updated_conditions = Map.merge(base_conditions, reactive_headers)

              case Ash.update(created_test, %{"conditions" => updated_conditions},
                     actor: current_user,
                     tenant: tenant_id,
                     authorize?: true
                   ) do
                {:ok, updated_test} ->
                  header_count = map_size(reactive_headers)

                  condition_desc =
                    if header_count > 0 do
                      "URL + #{header_count} header condition(s)"
                    else
                      "URL condition"
                    end

                  # Create a notification with a link to edit the test
                  test_type_name = if test_type == :mock, do: "Mock", else: "Assertion"
                  message = "#{test_type_name} created with #{condition_desc}"

                  # Build return URL to come back to current monitor view
                  return_to = build_current_uri(socket.assigns.url_params)

                  edit_url =
                    "/tests/#{updated_test.id}/edit?return_to=#{URI.encode_www_form(return_to)}"

                  socket =
                    socket
                    |> put_flash(:info, message)
                    |> push_event("notification", %{
                      type: "success",
                      message: message,
                      link: edit_url,
                      link_text: "Edit #{String.downcase(test_type_name)}",
                      duration: 10000
                    })

                  {:noreply, socket}

                {:error, update_error} ->
                  Logger.error(
                    "[ProxyMonitorLive] Failed to update test conditions: #{inspect(update_error)}"
                  )

                  # Still created successfully, just without the condition
                  test_type_name = if test_type == :mock, do: "Mock", else: "Assertion"

                  socket =
                    notify_success(socket, "#{test_type_name} created (without conditions)")

                  {:noreply, socket}
              end

            {:error, error} ->
              test_type_name = if test_type == :mock, do: "mock", else: "assertion"

              Logger.error(
                "[ProxyMonitorLive] Failed to create #{test_type_name}: #{inspect(error)}"
              )

              socket = notify_error(socket, "Failed to create #{test_type_name}")
              {:noreply, socket}
          end
        else
          test_type_name = if test_type == :mock, do: "mock", else: "assertion"

          socket =
            notify_error(socket, "Request must have a response to create a #{test_type_name}")

          {:noreply, socket}
        end

      {:error, _} ->
        socket = notify_error(socket, "Request not found")
        {:noreply, socket}
    end
  end

  defp apply_filters_immediately(socket, filters) do
    apply_filters_immediately(socket, filters, true)
  end

  defp apply_filters_immediately(socket, filters, should_update_url) do
    # Validate size filters
    filter_errors = validate_size_filters(filters)

    # Calculate date range for queries
    {from_date, to_date} =
      calculate_date_range(
        socket.assigns.recorded_time_range,
        socket.assigns.date_from,
        socket.assigns.date_to,
        socket.assigns.timezone
      )

    # Get total count and load first page
    total_count =
      count_http_exchanges_with_date_range(
        from_date,
        to_date,
        socket.assigns.current_user
      )

    exchanges =
      load_http_exchanges_with_date_range(
        from_date,
        to_date,
        filters,
        socket.assigns.current_user,
        page: 1,
        per_page: socket.assigns.recorded_per_page
      )

    filtered_exchanges = apply_filters(exchanges, filters)
    active_count = count_active_filters(filters)

    # Clear expanded rows when filters change to avoid confusion
    socket =
      socket
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:recorded_page, 1)
      |> assign(:recorded_total_count, total_count)
      |> stream(:http_exchanges, filtered_exchanges, reset: true)
      |> assign(:displayed_count, length(filtered_exchanges))
      |> assign(:total_count, total_count)
      |> assign(:active_filter_count, active_count)
      |> assign(:filter_timer, nil)
      |> assign(:filter_errors, filter_errors)

    socket =
      if should_update_url do
        # Update URL with current filters (replace history to avoid cluttering back button)
        # First remove all HTTP filter keys, then merge the active ones
        http_filter_keys = [
          "all",
          "id",
          "methods",
          "status",
          "protocol",
          "client_protocol",
          "url",
          "query_params",
          "headers",
          "body",
          "response_time_min",
          "response_time_max",
          "request_body_size",
          "response_body_size",
          "row_limit"
        ]

        url_params =
          socket.assigns.url_params
          |> Enum.reject(fn {key, _value} -> key in http_filter_keys end)
          |> Enum.into(%{})
          |> Map.merge(filters_to_url_params(filters))

        current_uri = build_current_uri(url_params)

        socket
        |> assign(:url_params, url_params)
        |> assign(:current_uri, current_uri)
        |> push_patch(to: current_uri, replace: true)
      else
        socket
      end

    {:noreply, socket}
  end

  defp apply_ws_session_filters_immediately(socket, filters) do
    # Calculate active filter count
    active_count = count_active_ws_session_filters(filters)

    # Build URL params with WebSocket session filters
    # First remove all WebSocket session filter keys, then merge the active ones
    ws_session_filter_keys = ["url", "status", "upstream_host"]

    url_params =
      socket.assigns.url_params
      |> Enum.reject(fn {key, _value} -> key in ws_session_filter_keys end)
      |> Enum.into(%{})
      |> Map.merge(ws_session_filters_to_url_params(filters))

    current_uri = build_current_uri(url_params)

    # Update assigns and reload data
    socket =
      socket
      |> assign(:ws_session_filters, filters)
      |> assign(:ws_session_filter_form, to_form(filters))
      |> assign(:ws_session_active_filter_count, active_count)
      |> assign(:ws_page, 1)
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> assign(:ws_session_filter_timer, nil)
      |> load_websocket_data()
      |> push_patch(to: current_uri, replace: true)

    {:noreply, socket}
  end

  defp apply_ws_message_filters_immediately(socket, filters, should_push_patch \\ true) do
    # Calculate active filter count
    active_count = count_active_ws_message_filters(filters)

    # Build URL params with WebSocket message filters
    # First remove all WebSocket message filter keys, then merge the active ones
    ws_message_filter_keys = [
      "session_id",
      "url",
      "direction",
      "message_type",
      "payload",
      "size_min",
      "size_max",
      "row_limit"
    ]

    url_params =
      socket.assigns.url_params
      |> Enum.reject(fn {key, _value} -> key in ws_message_filter_keys end)
      |> Enum.into(%{})
      |> Map.merge(ws_message_filters_to_url_params(filters))

    current_uri = build_current_uri(url_params)

    # Update the filters and filter form
    socket =
      socket
      |> assign(:ws_message_filters, filters)
      |> assign(:ws_message_filter_form, to_form(filters))
      |> assign(:ws_active_filter_count, active_count)
      |> assign(:ws_messages_page, 1)
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> assign(:ws_message_filter_timer, nil)

    # Reload messages with new filters
    current_user = socket.assigns.current_user
    socket = load_websocket_messages(socket, filters, current_user)

    socket =
      if should_push_patch do
        push_patch(socket, to: current_uri, replace: true)
      else
        socket
      end

    {:noreply, socket}
  end

  defp has_text_input_changes?(old_filters, new_filters) do
    old_filters["all"] != new_filters["all"] or
      old_filters["url"] != new_filters["url"] or
      old_filters["query_params"] != new_filters["query_params"] or
      old_filters["headers"] != new_filters["headers"] or
      old_filters["body"] != new_filters["body"] or
      old_filters["response_time_min"] != new_filters["response_time_min"] or
      old_filters["response_time_max"] != new_filters["response_time_max"] or
      old_filters["request_body_size"] != new_filters["request_body_size"] or
      old_filters["response_body_size"] != new_filters["response_body_size"]
  end

  defp has_ws_session_text_input_changes?(old_filters, new_filters) do
    old_filters["url"] != new_filters["url"] or
      old_filters["upstream_host"] != new_filters["upstream_host"]
  end

  defp has_ws_message_text_input_changes?(old_filters, new_filters) do
    old_filters["session_id"] != new_filters["session_id"] or
      old_filters["url"] != new_filters["url"] or
      old_filters["payload"] != new_filters["payload"] or
      old_filters["size_min"] != new_filters["size_min"] or
      old_filters["size_max"] != new_filters["size_max"]
  end

  defp is_clearing_filter?(old_filters, new_filters) do
    # Check if any field went from having a value to being empty
    Enum.any?(old_filters, fn {key, old_value} ->
      new_value = Map.get(new_filters, key, "")
      old_value not in ["", nil, "all"] and new_value in ["", nil, "all"]
    end)
  end

  defp needs_extra_fields_for_filters?(filters) do
    # Check if any filter that needs extra fields is active
    filters["all"] not in [nil, ""] or
      filters["headers"] not in [nil, ""] or
      filters["query_params"] not in [nil, ""] or
      filters["body"] not in [nil, ""]
  end

  # Define default arguments once
  defp load_http_exchanges_with_time(time_range_minutes, filters, current_user, opts) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 20)
    offset = (page - 1) * per_page

    # Calculate cutoff time based on time range
    cutoff_time = DateTime.add(DateTime.utc_now(), -time_range_minutes, :minute)

    # Base fields always needed for table display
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
      :proxy_user_id,
      :rules_applied,
      :applied_rule_ids,
      :rule_evaluation_mode,
      :rule_evaluation_time_us,
      :compiled_rules_version,
      :test_executed,
      :executed_test_id,
      :test_execution_id,
      :test_assertion_failed,
      :protocol_version,
      :client_protocol,
      :protocol_negotiated,
      :alpn_protocol,
      :http2_stream_id,
      :http2_multiplexed
    ]

    # Add fields needed for filtering if filters are active
    fields =
      if needs_extra_fields_for_filters?(filters) do
        base_fields ++
          [
            :request_headers,
            :query_params,
            :user_agent,
            :client_ip,
            :request_text_body,
            :request_binary_body,
            :response_headers,
            :response_text_body,
            :response_binary_body
          ]
      else
        base_fields
      end

    query =
      HttpExchange
      |> Ash.Query.filter(requested_at >= ^cutoff_time)
      |> Ash.Query.sort(requested_at: :desc)
      |> Ash.Query.offset(offset)
      |> Ash.Query.limit(per_page)
      |> Ash.Query.select(fields)

    # Apply method filter at database level if provided
    query =
      case filters["methods"] do
        methods when is_list(methods) and length(methods) > 0 ->
          require Logger
          Logger.info("Applying database method filter: #{inspect(methods)}")
          Ash.Query.filter(query, method in ^methods)

        other ->
          require Logger
          Logger.info("No method filter applied, got: #{inspect(other)}")
          query
      end

    # Apply URL filter at database level if provided
    query =
      case filters["url"] do
        url when is_binary(url) and url != "" ->
          require Logger
          Logger.info("Applying database URL filter: #{inspect(url)}")
          Ash.Query.filter(query, contains(url, ^url))

        _ ->
          query
      end

    # Apply ID filter at database level - supports partial UUID matching with OR (|) separator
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
            require Logger
            Logger.info("Applying database ID filter: #{inspect(id_terms)}")

            # Build OR conditions for each ID term using fragment for partial UUID matching
            Enum.reduce(id_terms, query, fn term, acc_query ->
              Ash.Query.filter(acc_query, fragment("CAST(? AS TEXT) ILIKE ?", id, ^"%#{term}%"))
            end)
          end

        _ ->
          query
      end

    # Apply status filter at database level if provided
    query =
      case filters["status"] do
        status when is_binary(status) and status != "" ->
          require Logger
          Logger.info("Applying database status filter: #{inspect(status)}")
          # Support comma-separated status codes
          status_codes =
            status
            |> String.split(",")
            |> Enum.map(&String.trim/1)
            |> Enum.flat_map(fn code ->
              case Integer.parse(code) do
                {int, ""} ->
                  [int]

                {_int, _remainder} ->
                  Logger.warning("Invalid status code format, ignoring: #{inspect(code)}")
                  []

                :error ->
                  Logger.warning("Invalid status code format, ignoring: #{inspect(code)}")
                  []
              end
            end)

          if status_codes == [] do
            query
          else
            Ash.Query.filter(query, status_code in ^status_codes)
          end

        _ ->
          query
      end

    # Apply protocol filter at database level if provided
    query =
      case filters["protocol"] do
        "http1" ->
          require Logger
          Logger.info("Applying database protocol filter: HTTP/1.x")
          Ash.Query.filter(query, protocol_version in ["HTTP/1.0", "HTTP/1.1"])

        "http2" ->
          require Logger
          Logger.info("Applying database protocol filter: HTTP/2")
          Ash.Query.filter(query, protocol_version == "HTTP/2")

        "none" ->
          require Logger
          Logger.info("Applying database protocol filter: none")
          Ash.Query.filter(query, is_nil(protocol_version) or protocol_version == "")

        _ ->
          query
      end

    # Apply client protocol filter at database level if provided
    query =
      case filters["client_protocol"] do
        "http1" ->
          require Logger
          Logger.info("Applying database client protocol filter: HTTP/1.x")
          Ash.Query.filter(query, client_protocol in ["HTTP/1.0", "HTTP/1.1"])

        "http2" ->
          require Logger
          Logger.info("Applying database client protocol filter: HTTP/2")
          Ash.Query.filter(query, client_protocol in ["HTTP/2", "HTTP/2.0"])

        "none" ->
          require Logger
          Logger.info("Applying database client protocol filter: none")
          Ash.Query.filter(query, is_nil(client_protocol) or client_protocol == "")

        _ ->
          query
      end

    # Apply response time filters at database level if provided
    query =
      case filters["response_time_min"] do
        min when is_binary(min) and min != "" ->
          case Integer.parse(min) do
            {min_value, ""} ->
              require Logger
              Logger.info("Applying database response_time_min filter: >= #{min_value}ms")
              Ash.Query.filter(query, response_time_ms >= ^min_value)

            _ ->
              query
          end

        _ ->
          query
      end

    query =
      case filters["response_time_max"] do
        max when is_binary(max) and max != "" ->
          case Integer.parse(max) do
            {max_value, ""} ->
              require Logger
              Logger.info("Applying database response_time_max filter: <= #{max_value}ms")
              Ash.Query.filter(query, response_time_ms <= ^max_value)

            _ ->
              query
          end

        _ ->
          query
      end

    # Apply request body size filter at database level if provided
    query =
      case filters["request_body_size"] do
        size when is_binary(size) and size != "" ->
          case parse_size_filter(size) do
            {:ok, operator, size_bytes, _unit} ->
              require Logger

              Logger.info(
                "Applying database request_body_size filter: #{operator} #{size_bytes} bytes"
              )

              case operator do
                :>= -> Ash.Query.filter(query, request_body_size >= ^size_bytes)
                :<= -> Ash.Query.filter(query, request_body_size <= ^size_bytes)
                :> -> Ash.Query.filter(query, request_body_size > ^size_bytes)
                :< -> Ash.Query.filter(query, request_body_size < ^size_bytes)
                :== -> Ash.Query.filter(query, request_body_size == ^size_bytes)
              end

            :error ->
              query
          end

        _ ->
          query
      end

    # Apply response body size filter at database level if provided
    query =
      case filters["response_body_size"] do
        size when is_binary(size) and size != "" ->
          case parse_size_filter(size) do
            {:ok, operator, size_bytes, _unit} ->
              require Logger

              Logger.info(
                "Applying database response_body_size filter: #{operator} #{size_bytes} bytes"
              )

              case operator do
                :>= -> Ash.Query.filter(query, response_body_size >= ^size_bytes)
                :<= -> Ash.Query.filter(query, response_body_size <= ^size_bytes)
                :> -> Ash.Query.filter(query, response_body_size > ^size_bytes)
                :< -> Ash.Query.filter(query, response_body_size < ^size_bytes)
                :== -> Ash.Query.filter(query, response_body_size == ^size_bytes)
              end

            :error ->
              query
          end

        _ ->
          query
      end

    # Set tenant context if user has current_tenant_id
    query =
      if current_user && current_user.current_tenant_id do
        Ash.Query.set_tenant(query, current_user.current_tenant_id)
      else
        query
      end

    # Use the current_user as actor if available, otherwise system
    actor = current_user || :system

    case Ash.read(query, actor: actor, authorize?: current_user != nil) do
      {:ok, exchanges} ->
        Logger.info(
          "Loaded #{length(exchanges)} exchanges (page #{page}, offset #{offset}) from last #{time_range_minutes} minutes with filters: #{inspect(filters["methods"])}"
        )

        if length(exchanges) > 0 do
          Logger.info("First exchange method: #{hd(exchanges).method}")
        end

        # Load proxy_user relationship to show display names
        case Ash.load(exchanges, [:proxy_user],
               actor: actor,
               authorize?: current_user != nil,
               tenant: current_user && current_user.current_tenant_id
             ) do
          {:ok, loaded_exchanges} ->
            build_exchanges_from_table(loaded_exchanges)

          _ ->
            build_exchanges_from_table(exchanges)
        end

      {:error, reason} ->
        require Logger
        Logger.error("Failed to load HTTP exchanges: #{inspect(reason)}")
        []
    end
  end

  defp count_http_exchanges_with_time(time_range_minutes, current_user) do
    # Calculate cutoff time based on time range
    cutoff_time = DateTime.add(DateTime.utc_now(), -time_range_minutes, :minute)

    query =
      HttpExchange
      |> Ash.Query.filter(requested_at >= ^cutoff_time)

    # Set tenant context if user has current_tenant_id
    query =
      if current_user && current_user.current_tenant_id do
        Ash.Query.set_tenant(query, current_user.current_tenant_id)
      else
        query
      end

    actor = current_user || :system

    case Ash.count(query, actor: actor, authorize?: current_user != nil) do
      {:ok, count} ->
        count

      {:error, reason} ->
        Logger.error("Failed to count HTTP exchanges: #{inspect(reason)}")
        0
    end
  end

  # Date-range-based versions of the exchange functions for custom time ranges
  defp count_http_exchanges_with_date_range(nil, nil, current_user) do
    # No date filter - return 0 or count all
    count_http_exchanges_with_time(5, current_user)
  end

  defp count_http_exchanges_with_date_range(from_date, to_date, current_user) do
    query =
      HttpExchange
      |> then(fn q ->
        if from_date, do: Ash.Query.filter(q, requested_at >= ^from_date), else: q
      end)
      |> then(fn q -> if to_date, do: Ash.Query.filter(q, requested_at <= ^to_date), else: q end)

    # Set tenant context if user has current_tenant_id
    query =
      if current_user && current_user.current_tenant_id do
        Ash.Query.set_tenant(query, current_user.current_tenant_id)
      else
        query
      end

    actor = current_user || :system

    case Ash.count(query, actor: actor, authorize?: current_user != nil) do
      {:ok, count} ->
        count

      {:error, reason} ->
        Logger.error("Failed to count HTTP exchanges with date range: #{inspect(reason)}")
        0
    end
  end

  defp load_http_exchanges_with_date_range(nil, nil, filters, current_user, opts) do
    # No date filter - use default 5 minute range
    load_http_exchanges_with_time(5, filters, current_user, opts)
  end

  defp load_http_exchanges_with_date_range(from_date, to_date, filters, current_user, opts) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 20)
    offset = (page - 1) * per_page

    # Base fields always needed for table display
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
      :proxy_user_id,
      :rules_applied,
      :applied_rule_ids,
      :rule_evaluation_mode,
      :rule_evaluation_time_us,
      :compiled_rules_version,
      :test_executed,
      :executed_test_id,
      :test_execution_id,
      :test_assertion_failed,
      :protocol_version,
      :client_protocol,
      :protocol_negotiated,
      :alpn_protocol,
      :http2_stream_id,
      :http2_multiplexed
    ]

    # Add fields needed for filtering if filters are active
    fields =
      if needs_extra_fields_for_filters?(filters) do
        base_fields ++
          [
            :request_headers,
            :query_params,
            :user_agent,
            :client_ip,
            :request_text_body,
            :request_binary_body,
            :response_headers,
            :response_text_body,
            :response_binary_body
          ]
      else
        base_fields
      end

    query =
      HttpExchange
      |> then(fn q ->
        if from_date, do: Ash.Query.filter(q, requested_at >= ^from_date), else: q
      end)
      |> then(fn q -> if to_date, do: Ash.Query.filter(q, requested_at <= ^to_date), else: q end)
      |> Ash.Query.sort(requested_at: :desc)
      |> Ash.Query.offset(offset)
      |> Ash.Query.limit(per_page)
      |> Ash.Query.select(fields)

    # Apply method filter at database level if provided
    query =
      case filters["methods"] do
        methods when is_list(methods) and length(methods) > 0 ->
          Ash.Query.filter(query, method in ^methods)

        _ ->
          query
      end

    # Apply URL filter at database level if provided
    query =
      case filters["url"] do
        url when is_binary(url) and url != "" ->
          Ash.Query.filter(query, contains(url, ^url))

        _ ->
          query
      end

    # Apply ID filter at database level
    query =
      case filters["id"] do
        id_filter when is_binary(id_filter) and id_filter != "" ->
          id_terms =
            id_filter
            |> String.split("|")
            |> Enum.map(&String.trim/1)
            |> Enum.reject(&(&1 == ""))

          if Enum.empty?(id_terms) do
            query
          else
            Enum.reduce(id_terms, query, fn term, acc_query ->
              Ash.Query.filter(acc_query, fragment("CAST(? AS TEXT) ILIKE ?", id, ^"%#{term}%"))
            end)
          end

        _ ->
          query
      end

    # Apply status filter at database level if provided
    query =
      case filters["status"] do
        status when is_binary(status) and status != "" ->
          status_codes =
            status
            |> String.split(",")
            |> Enum.map(&String.trim/1)
            |> Enum.flat_map(fn code ->
              case Integer.parse(code) do
                {int, ""} -> [int]
                _ -> []
              end
            end)

          if status_codes == [] do
            query
          else
            Ash.Query.filter(query, status_code in ^status_codes)
          end

        _ ->
          query
      end

    # Apply protocol filter at database level if provided
    query =
      case filters["protocol"] do
        "http1" -> Ash.Query.filter(query, protocol_version in ["HTTP/1.0", "HTTP/1.1"])
        "http2" -> Ash.Query.filter(query, protocol_version == "HTTP/2")
        "none" -> Ash.Query.filter(query, is_nil(protocol_version) or protocol_version == "")
        _ -> query
      end

    # Apply client protocol filter at database level if provided
    query =
      case filters["client_protocol"] do
        "http1" -> Ash.Query.filter(query, client_protocol in ["HTTP/1.0", "HTTP/1.1"])
        "http2" -> Ash.Query.filter(query, client_protocol in ["HTTP/2", "HTTP/2.0"])
        "none" -> Ash.Query.filter(query, is_nil(client_protocol) or client_protocol == "")
        _ -> query
      end

    # Apply response time filters at database level
    query =
      case filters["response_time_min"] do
        min when is_binary(min) and min != "" ->
          case Integer.parse(min) do
            {min_ms, ""} -> Ash.Query.filter(query, response_time_ms >= ^min_ms)
            _ -> query
          end

        _ ->
          query
      end

    query =
      case filters["response_time_max"] do
        max when is_binary(max) and max != "" ->
          case Integer.parse(max) do
            {max_ms, ""} -> Ash.Query.filter(query, response_time_ms <= ^max_ms)
            _ -> query
          end

        _ ->
          query
      end

    # Apply request body size filter at database level if provided
    query =
      case filters["request_body_size"] do
        size when is_binary(size) and size != "" ->
          case parse_size_filter(size) do
            {:ok, operator, size_bytes, _unit} ->
              case operator do
                :>= -> Ash.Query.filter(query, request_body_size >= ^size_bytes)
                :<= -> Ash.Query.filter(query, request_body_size <= ^size_bytes)
                :> -> Ash.Query.filter(query, request_body_size > ^size_bytes)
                :< -> Ash.Query.filter(query, request_body_size < ^size_bytes)
                :== -> Ash.Query.filter(query, request_body_size == ^size_bytes)
              end

            :error ->
              query
          end

        _ ->
          query
      end

    # Apply response body size filter at database level if provided
    query =
      case filters["response_body_size"] do
        size when is_binary(size) and size != "" ->
          case parse_size_filter(size) do
            {:ok, operator, size_bytes, _unit} ->
              case operator do
                :>= -> Ash.Query.filter(query, response_body_size >= ^size_bytes)
                :<= -> Ash.Query.filter(query, response_body_size <= ^size_bytes)
                :> -> Ash.Query.filter(query, response_body_size > ^size_bytes)
                :< -> Ash.Query.filter(query, response_body_size < ^size_bytes)
                :== -> Ash.Query.filter(query, response_body_size == ^size_bytes)
              end

            :error ->
              query
          end

        _ ->
          query
      end

    # Set tenant context if user has current_tenant_id
    query =
      if current_user && current_user.current_tenant_id do
        Ash.Query.set_tenant(query, current_user.current_tenant_id)
      else
        query
      end

    # Use the current_user as actor if available, otherwise system
    actor = current_user || :system

    case Ash.read(query, actor: actor, authorize?: current_user != nil) do
      {:ok, exchanges} ->
        # Load proxy_user relationship to show display names
        case Ash.load(exchanges, [:proxy_user],
               actor: actor,
               authorize?: current_user != nil,
               tenant: current_user && current_user.current_tenant_id
             ) do
          {:ok, loaded_exchanges} ->
            build_exchanges_from_table(loaded_exchanges)

          _ ->
            build_exchanges_from_table(exchanges)
        end

      {:error, reason} ->
        Logger.error("Failed to load HTTP exchanges with date range: #{inspect(reason)}")
        []
    end
  end

  defp load_error_exchanges(time_range_minutes, filters, current_user, opts) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 20)
    offset = (page - 1) * per_page

    # Calculate cutoff time based on time range
    cutoff_time = DateTime.add(DateTime.utc_now(), -time_range_minutes, :minute)

    # Start with base query for certificate errors
    query =
      CertificateError
      |> Ash.Query.filter(occurred_at >= ^cutoff_time)

    # Apply host filter if specified (supporting both "url" and "host" keys for backward compatibility)
    query =
      case Map.get(filters, "host", Map.get(filters, "url", "")) do
        "" -> query
        host_pattern -> Ash.Query.filter(query, contains(host, ^host_pattern))
      end

    # Apply error message filter if specified
    query =
      case Map.get(filters, "message", "") do
        "" -> query
        msg_pattern -> Ash.Query.filter(query, contains(error_message, ^msg_pattern))
      end

    # Apply direction filter if specified
    query =
      case Map.get(filters, "direction", "") do
        "" -> query
        "upstream" -> Ash.Query.filter(query, error_direction == :upstream)
        "client_handshake" -> Ash.Query.filter(query, error_direction == :client_handshake)
        _ -> query
      end

    query =
      query
      |> Ash.Query.sort(occurred_at: :desc)
      |> Ash.Query.offset(offset)
      |> Ash.Query.limit(per_page)

    # Set tenant context if user has current_tenant_id
    query =
      if current_user && current_user.current_tenant_id do
        Ash.Query.set_tenant(query, current_user.current_tenant_id)
      else
        query
      end

    # Use the current_user as actor if available, otherwise system
    actor = current_user || :system

    case Ash.read(query, actor: actor, authorize?: current_user != nil) do
      {:ok, errors} ->
        Logger.info(
          "Loaded #{length(errors)} certificate errors (page #{page}, offset #{offset})"
        )

        errors

      {:error, reason} ->
        Logger.error("Failed to load certificate errors: #{inspect(reason)}")
        []
    end
  end

  defp count_error_exchanges(time_range_minutes, filters, current_user) do
    # Calculate cutoff time based on time range
    cutoff_time = DateTime.add(DateTime.utc_now(), -time_range_minutes, :minute)

    query =
      CertificateError
      |> Ash.Query.filter(occurred_at >= ^cutoff_time)

    # Apply host filter if specified (supporting both "url" and "host" keys for backward compatibility)
    query =
      case Map.get(filters, "host", Map.get(filters, "url", "")) do
        "" -> query
        host_pattern -> Ash.Query.filter(query, contains(host, ^host_pattern))
      end

    # Apply error message filter if specified
    query =
      case Map.get(filters, "message", "") do
        "" -> query
        msg_pattern -> Ash.Query.filter(query, contains(error_message, ^msg_pattern))
      end

    # Apply direction filter if specified
    query =
      case Map.get(filters, "direction", "") do
        "" -> query
        "upstream" -> Ash.Query.filter(query, error_direction == :upstream)
        "client_handshake" -> Ash.Query.filter(query, error_direction == :client_handshake)
        _ -> query
      end

    # Set tenant context if user has current_tenant_id
    query =
      if current_user && current_user.current_tenant_id do
        Ash.Query.set_tenant(query, current_user.current_tenant_id)
      else
        query
      end

    actor = current_user || :system

    case Ash.count(query, actor: actor, authorize?: current_user != nil) do
      {:ok, count} ->
        count

      {:error, reason} ->
        Logger.error("Failed to count certificate errors: #{inspect(reason)}")
        0
    end
  end

  defp count_active_error_filters(filters) do
    Enum.count(filters, fn {_key, value} -> value != "" end)
  end

  defp get_last_request_id([]), do: nil
  defp get_last_request_id([%{id: id} | _]), do: id

  # Removed unused batch_stream_operations function

  # UNUSED:   defp build_exchanges(requests) do
  # UNUSED:     Enum.map(requests, fn request ->
  # UNUSED:       # Response is already loaded from the initial query
  # UNUSED:       response =
  # UNUSED:         case request.response do
  # UNUSED:           %ProxyResponse{} = resp -> resp
  # UNUSED:           _ -> nil
  # UNUSED:         end
  # UNUSED: 
  # UNUSED:       %{
  # UNUSED:         id: request.id,
  # UNUSED:         request: request,
  # UNUSED:         response: response,
  # UNUSED:         timestamp: request.requested_at,
  # UNUSED:         # Default to collapsed
  # UNUSED:         expanded: false
  # UNUSED:       }
  # UNUSED:     end)
  # UNUSED:   end

  defp build_exchanges_from_table(exchanges) do
    Enum.map(exchanges, fn exchange ->
      # Pass the exchange directly, just add expanded state and proxy_user_name
      exchange
      |> Map.put(:expanded, false)
      |> Map.put(:proxy_user_name, get_proxy_user_name(exchange))
    end)
  end

  # Apply in-memory filters that can't be done at database level
  # Most filters are now applied at database level in load_http_exchanges_with_time
  # Only the "all" filter (cross-field search) and query_params/headers/body filters
  # (which may involve data masking) are kept here
  # Note: ID filter is now at database level for better performance
  defp apply_filters(exchanges, filters) do
    exchanges
    |> filter_by_all(filters["all"])
    |> filter_by_query_params(filters["query_params"])
    |> filter_by_headers(filters["headers"])
    |> filter_by_body(filters["body"])
  end

  defp filter_by_id(exchanges, nil), do: exchanges
  defp filter_by_id(exchanges, ""), do: exchanges

  defp filter_by_id(exchanges, id_filter) do
    search_terms = parse_or_terms(id_filter)

    exchanges
    |> Enum.filter(fn exchange ->
      # exchange.id is always the real database ID (row_id is used for DOM tracking)
      exchange_id = to_string(exchange.id) |> String.downcase()

      # Check if any search term matches
      Enum.any?(search_terms, fn term ->
        String.contains?(exchange_id, String.downcase(term))
      end)
    end)
  end

  defp filter_by_all(exchanges, nil), do: exchanges
  defp filter_by_all(exchanges, ""), do: exchanges

  defp filter_by_all(exchanges, search_query) do
    search_terms = parse_or_terms(search_query)

    exchanges
    |> Enum.filter(fn exchange ->
      # Create a single searchable string from all relevant fields
      searchable_content =
        [
          # Request fields
          exchange.method,
          exchange.url,
          headers_to_searchable_string(Map.get(exchange, :request_headers)),
          map_to_searchable_string(Map.get(exchange, :query_params)),
          get_body_content_from_exchange(exchange, :request),
          value_to_string(Map.get(exchange, :user_agent)),
          value_to_string(Map.get(exchange, :client_ip)),
          value_to_string(Map.get(exchange, :protocol_version)),

          # Response fields (if present)
          if exchange.status_code do
            [
              to_string(exchange.status_code),
              headers_to_searchable_string(Map.get(exchange, :response_headers)),
              get_body_content_from_exchange(exchange, :response)
            ]
          else
            []
          end
        ]
        |> List.flatten()
        |> Enum.filter(& &1)
        |> Enum.join(" ")
        |> String.downcase()

      # Check if any search term matches
      Enum.any?(search_terms, fn term ->
        String.contains?(searchable_content, String.downcase(term))
      end)
    end)
  end

  defp value_to_string(nil), do: ""
  defp value_to_string(%Ash.NotLoaded{}), do: ""
  defp value_to_string(value) when is_binary(value), do: value
  defp value_to_string(value), do: to_string(value)

  defp headers_to_searchable_string(nil), do: ""
  defp headers_to_searchable_string(%Ash.NotLoaded{}), do: ""

  defp headers_to_searchable_string(headers) when is_map(headers) do
    # Skip if it's a struct that's not a plain map
    if is_struct(headers) do
      ""
    else
      headers
      |> Enum.map(fn {key, value} -> "#{key}: #{value}" end)
      |> Enum.join(" ")
    end
  end

  defp headers_to_searchable_string(_), do: ""

  defp map_to_searchable_string(nil), do: ""
  defp map_to_searchable_string(%Ash.NotLoaded{}), do: ""

  defp map_to_searchable_string(map) when is_map(map) do
    # Skip if it's a struct that's not a plain map
    if is_struct(map) do
      ""
    else
      map
      |> Enum.map(fn {key, value} -> "#{key}=#{value}" end)
      |> Enum.join(" ")
    end
  end

  defp map_to_searchable_string(_), do: ""

  defp filter_by_methods(exchanges, nil), do: exchanges
  defp filter_by_methods(exchanges, []), do: exchanges

  # Handle string value (shouldn't happen but be defensive)
  defp filter_by_methods(exchanges, methods) when is_binary(methods) do
    require Logger
    Logger.debug("filter_by_methods received string: #{inspect(methods)}")
    filter_by_methods(exchanges, String.split(methods, ","))
  end

  defp filter_by_methods(exchanges, methods) when is_list(methods) do
    require Logger
    # Normalize methods to uppercase for case-insensitive comparison
    normalized_methods = Enum.map(methods, &String.upcase/1)

    Logger.debug(
      "Filtering #{length(exchanges)} exchanges by methods: #{inspect(normalized_methods)}"
    )

    result =
      Enum.filter(exchanges, fn exchange ->
        String.upcase(exchange.method) in normalized_methods
      end)

    Logger.debug("After method filter: #{length(result)} exchanges remain")
    result
  end

  defp filter_by_status(exchanges, nil), do: exchanges
  defp filter_by_status(exchanges, ""), do: exchanges

  defp filter_by_status(exchanges, status_filter) do
    # Support comma-separated status codes (e.g., "200,404,500")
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
      exchanges
    else
      Enum.filter(exchanges, fn exchange ->
        exchange.status_code in status_codes
      end)
    end
  end

  defp filter_by_protocol(exchanges, nil), do: exchanges
  defp filter_by_protocol(exchanges, ""), do: exchanges

  defp filter_by_protocol(exchanges, protocol_filter) do
    Logger.debug(
      "Filtering by protocol: #{protocol_filter}, exchanges count: #{length(exchanges)}"
    )

    result =
      Enum.filter(exchanges, fn exchange ->
        protocol = Map.get(exchange, :protocol_version, "")

        case protocol_filter do
          "http1" -> protocol in ["HTTP/1.0", "HTTP/1.1"]
          "http2" -> protocol == "HTTP/2"
          "none" -> protocol == "" or is_nil(protocol)
          _ -> true
        end
      end)

    Logger.debug("After protocol filter: #{length(result)} exchanges")
    result
  end

  defp filter_by_client_protocol(exchanges, nil), do: exchanges
  defp filter_by_client_protocol(exchanges, ""), do: exchanges

  defp filter_by_client_protocol(exchanges, client_protocol_filter) do
    Logger.debug(
      "Filtering by client protocol: #{client_protocol_filter}, exchanges count: #{length(exchanges)}"
    )

    result =
      Enum.filter(exchanges, fn exchange ->
        client_protocol = Map.get(exchange, :client_protocol, "")

        case client_protocol_filter do
          "http1" -> client_protocol in ["HTTP/1.0", "HTTP/1.1"]
          "http2" -> client_protocol in ["HTTP/2", "HTTP/2.0"]
          "none" -> client_protocol == "" or is_nil(client_protocol)
          _ -> true
        end
      end)

    Logger.debug("After client protocol filter: #{length(result)} exchanges")
    result
  end

  defp filter_by_url(exchanges, nil), do: exchanges
  defp filter_by_url(exchanges, ""), do: exchanges

  defp filter_by_url(exchanges, url_filter) do
    search_terms = parse_or_terms(url_filter)

    Enum.filter(exchanges, fn exchange ->
      lowercase_url = String.downcase(exchange.url)

      Enum.any?(search_terms, fn term ->
        String.contains?(lowercase_url, term)
      end)
    end)
  end

  defp filter_by_query_params(exchanges, nil), do: exchanges
  defp filter_by_query_params(exchanges, ""), do: exchanges

  defp filter_by_query_params(exchanges, query_filter) do
    search_terms = parse_or_terms(query_filter)

    Enum.filter(exchanges, fn exchange ->
      tenant_id = Map.get(exchange, :tenant_id)
      search_structured_query_params(Map.get(exchange, :query_params), search_terms, tenant_id)
    end)
  end

  defp search_structured_query_params(nil, _search_terms, _tenant_id), do: false
  defp search_structured_query_params(%Ash.NotLoaded{}, _search_terms, _tenant_id), do: false

  defp search_structured_query_params(query_params, search_terms, tenant_id)
       when is_map(query_params) do
    # Skip if it's a struct (like Ash.NotLoaded)
    if is_struct(query_params) do
      false
    else
      # Conditionally mask query parameters for search based on settings
      search_query_params = DataMasker.mask_query_params_for_search(query_params, tenant_id)

      # Convert query params map to a searchable string format
      query_text =
        search_query_params
        |> Enum.map(fn {key, value} -> "#{key}=#{value}" end)
        |> Enum.join("&")
        |> String.downcase()

      Enum.any?(search_terms, fn search_term ->
        String.contains?(query_text, search_term)
      end)
    end
  end

  defp filter_by_headers(exchanges, nil), do: exchanges
  defp filter_by_headers(exchanges, ""), do: exchanges

  defp filter_by_headers(exchanges, header_search) do
    search_terms = parse_or_terms(header_search)

    Enum.filter(exchanges, fn exchange ->
      tenant_id = Map.get(exchange, :tenant_id)

      request_match =
        search_headers_map_with_terms(
          Map.get(exchange, :request_headers),
          search_terms,
          tenant_id
        )

      response_match =
        if exchange.status_code do
          search_headers_map_with_terms(
            Map.get(exchange, :response_headers),
            search_terms,
            tenant_id
          )
        else
          false
        end

      request_match or response_match
    end)
  end

  defp search_headers_map_with_terms(nil, _search_terms, _tenant_id), do: false
  defp search_headers_map_with_terms(%Ash.NotLoaded{}, _search_terms, _tenant_id), do: false

  defp search_headers_map_with_terms(headers, search_terms, tenant_id) when is_map(headers) do
    # Skip if it's a struct (like Ash.NotLoaded)
    if is_struct(headers) do
      false
    else
      # Conditionally mask headers for search based on settings
      search_headers = DataMasker.mask_headers_for_search(headers, tenant_id)

      Enum.any?(search_terms, fn search_term ->
        Enum.any?(search_headers, fn {key, value} ->
          key_match = String.contains?(String.downcase(to_string(key)), search_term)
          value_match = String.contains?(String.downcase(to_string(value)), search_term)
          key_match or value_match
        end)
      end)
    end
  end

  defp filter_by_body(exchanges, nil), do: exchanges
  defp filter_by_body(exchanges, ""), do: exchanges

  defp filter_by_body(exchanges, body_search) do
    search_terms = parse_or_terms(body_search)

    Enum.filter(exchanges, fn exchange ->
      # For request body search, pass the exchange with request type
      request_match = search_body_content_exchange(exchange, :request, search_terms)

      # For response body search, pass the exchange with response type
      response_match =
        if exchange.status_code do
          search_body_content_exchange(exchange, :response, search_terms)
        else
          false
        end

      request_match or response_match
    end)
  end

  # Helper to get body content from exchange based on type
  defp get_body_content_from_exchange(exchange, :request) do
    cond do
      Map.has_key?(exchange, :request_text_body) and is_binary(exchange.request_text_body) ->
        exchange.request_text_body

      Map.has_key?(exchange, :request_binary_body) and is_binary(exchange.request_binary_body) ->
        case String.valid?(exchange.request_binary_body) do
          true -> exchange.request_binary_body
          false -> ""
        end

      true ->
        ""
    end
  end

  defp get_body_content_from_exchange(exchange, :response) do
    cond do
      Map.has_key?(exchange, :response_text_body) and is_binary(exchange.response_text_body) ->
        exchange.response_text_body

      Map.has_key?(exchange, :response_binary_body) and is_binary(exchange.response_binary_body) ->
        case String.valid?(exchange.response_binary_body) do
          true -> exchange.response_binary_body
          false -> ""
        end

      true ->
        ""
    end
  end

  # Helper for body search on exchange
  defp search_body_content_exchange(exchange, :request, search_terms) do
    search_body =
      cond do
        Map.has_key?(exchange, :request_text_body) and is_binary(exchange.request_text_body) ->
          exchange.request_text_body

        (Map.has_key?(exchange, :request_binary_body) and is_binary(exchange.request_binary_body)) &&
            String.valid?(exchange.request_binary_body) ->
          exchange.request_binary_body

        true ->
          ""
      end

    if search_body != "" do
      lowercase_body = String.downcase(search_body)

      Enum.any?(search_terms, fn search_term ->
        String.contains?(lowercase_body, search_term)
      end)
    else
      false
    end
  end

  defp search_body_content_exchange(exchange, :response, search_terms) do
    search_body =
      cond do
        Map.has_key?(exchange, :response_text_body) and is_binary(exchange.response_text_body) ->
          exchange.response_text_body

        (Map.has_key?(exchange, :response_binary_body) and
           is_binary(exchange.response_binary_body)) &&
            String.valid?(exchange.response_binary_body) ->
          exchange.response_binary_body

        true ->
          ""
      end

    if search_body != "" do
      lowercase_body = String.downcase(search_body)

      Enum.any?(search_terms, fn search_term ->
        String.contains?(lowercase_body, search_term)
      end)
    else
      false
    end
  end

  # Legacy function for backward compatibility (can be removed later)

  defp parse_or_terms(search_string) do
    search_string
    |> String.split("|")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&String.downcase/1)
  end

  defp filter_by_response_time(exchanges, min, max) do
    exchanges
    |> filter_by_response_time_min(min)
    |> filter_by_response_time_max(max)
  end

  defp filter_by_response_time_min(exchanges, nil), do: exchanges
  defp filter_by_response_time_min(exchanges, ""), do: exchanges

  defp filter_by_response_time_min(exchanges, min_str) do
    case Integer.parse(min_str) do
      {min, ""} ->
        Enum.filter(exchanges, fn exchange ->
          case exchange.response_time_ms do
            nil -> false
            time -> time >= min
          end
        end)

      _ ->
        exchanges
    end
  end

  defp filter_by_response_time_max(exchanges, nil), do: exchanges
  defp filter_by_response_time_max(exchanges, ""), do: exchanges

  defp filter_by_response_time_max(exchanges, max_str) do
    case Integer.parse(max_str) do
      {max, ""} ->
        Enum.filter(exchanges, fn exchange ->
          case exchange.response_time_ms do
            nil -> false
            time -> time <= max
          end
        end)

      _ ->
        exchanges
    end
  end

  # Body size filtering functions

  defp filter_by_request_body_size(exchanges, nil), do: exchanges
  defp filter_by_request_body_size(exchanges, ""), do: exchanges

  defp filter_by_request_body_size(exchanges, size_filter) do
    case parse_size_filter(size_filter) do
      {:ok, operator, size_bytes, unit} ->
        Enum.filter(exchanges, fn exchange ->
          request_size = Map.get(exchange, :request_body_size, 0) || 0
          apply_size_filter(request_size, operator, size_bytes, unit)
        end)

      :error ->
        exchanges
    end
  end

  defp filter_by_response_body_size(exchanges, nil), do: exchanges
  defp filter_by_response_body_size(exchanges, ""), do: exchanges

  defp filter_by_response_body_size(exchanges, size_filter) do
    case parse_size_filter(size_filter) do
      {:ok, operator, size_bytes, unit} ->
        Enum.filter(exchanges, fn exchange ->
          if exchange.status_code do
            response_size = Map.get(exchange, :response_body_size, 0) || 0
            apply_size_filter(response_size, operator, size_bytes, unit)
          else
            false
          end
        end)

      :error ->
        exchanges
    end
  end

  # Filter by date range (for custom time range filtering of broadcasted messages)
  defp filter_by_date_range(exchanges, nil), do: exchanges
  defp filter_by_date_range(exchanges, {nil, nil}), do: exchanges

  defp filter_by_date_range(exchanges, {from_date, to_date}) do
    Enum.filter(exchanges, fn exchange ->
      # Get the timestamp from the exchange
      timestamp =
        Map.get(exchange, :requested_at) ||
          Map.get(exchange, :timestamp) ||
          Map.get(exchange, :created_at)

      cond do
        is_nil(timestamp) ->
          # If no timestamp, allow the message through
          true

        from_date && to_date ->
          # Both dates provided - check if timestamp is within range
          DateTime.compare(timestamp, from_date) in [:gt, :eq] &&
            DateTime.compare(timestamp, to_date) in [:lt, :eq]

        from_date ->
          # Only from_date provided
          DateTime.compare(timestamp, from_date) in [:gt, :eq]

        to_date ->
          # Only to_date provided
          DateTime.compare(timestamp, to_date) in [:lt, :eq]

        true ->
          # No valid date range
          true
      end
    end)
  end

  # Parse size filter input like ">100KB", "<1MB", "500KB"
  defp parse_size_filter(input) when is_binary(input) do
    input = String.trim(input)

    cond do
      String.starts_with?(input, ">=") ->
        case parse_size_with_unit(String.slice(input, 2..-1//1)) do
          {:ok, bytes, _unit} -> {:ok, :>=, bytes, nil}
          :error -> :error
        end

      String.starts_with?(input, "<=") ->
        case parse_size_with_unit(String.slice(input, 2..-1//1)) do
          {:ok, bytes, _unit} -> {:ok, :<=, bytes, nil}
          :error -> :error
        end

      String.starts_with?(input, ">") ->
        case parse_size_with_unit(String.slice(input, 1..-1//1)) do
          {:ok, bytes, _unit} -> {:ok, :>, bytes, nil}
          :error -> :error
        end

      String.starts_with?(input, "<") ->
        case parse_size_with_unit(String.slice(input, 1..-1//1)) do
          {:ok, bytes, _unit} -> {:ok, :<, bytes, nil}
          :error -> :error
        end

      String.starts_with?(input, "=") ->
        case parse_size_with_unit(String.slice(input, 1..-1//1)) do
          {:ok, bytes, unit} -> {:ok, :==, bytes, unit}
          :error -> :error
        end

      true ->
        # Default to == (equal to) if no operator specified
        case parse_size_with_unit(input) do
          {:ok, bytes, unit} -> {:ok, :==, bytes, unit}
          :error -> :error
        end
    end
  end

  # Extract top-level domain from a host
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

  # Validate size filter inputs
  defp validate_size_filters(filters) do
    errors = %{}

    # Validate row limit
    errors =
      case validate_row_limit(filters["row_limit"]) do
        {:ok, _} ->
          errors

        {:error, message} ->
          Map.put(errors, :row_limit, message)
      end

    # Validate request body size filter
    errors =
      case filters["request_body_size"] do
        nil ->
          errors

        "" ->
          errors

        size_filter ->
          case parse_size_filter(size_filter) do
            {:ok, _, _, _} ->
              errors

            :error ->
              Map.put(
                errors,
                :request_body_size,
                "Invalid format. Use: >100KB, <1MB, 500KB (exact), etc."
              )
          end
      end

    # Validate response body size filter
    case filters["response_body_size"] do
      nil ->
        errors

      "" ->
        errors

      size_filter ->
        case parse_size_filter(size_filter) do
          {:ok, _, _, _} ->
            errors

          :error ->
            Map.put(
              errors,
              :response_body_size,
              "Invalid format. Use: >100KB, <1MB, 500KB (exact), etc."
            )
        end
    end
  end

  # Parse size with unit like "100KB", "1MB", "500" (bytes)
  # Returns {:ok, bytes, unit} where unit is :gb, :mb, :kb, :b or nil
  defp parse_size_with_unit(input) when is_binary(input) do
    input = String.trim(input)
    upper_input = String.upcase(input)

    cond do
      String.ends_with?(upper_input, "GB") ->
        num_part = String.slice(input, 0..-3//1)

        case parse_number(num_part) do
          {:ok, num} -> {:ok, trunc(num * 1024 * 1024 * 1024), :gb}
          :error -> :error
        end

      String.ends_with?(upper_input, "MB") ->
        num_part = String.slice(input, 0..-3//1)

        case parse_number(num_part) do
          {:ok, num} -> {:ok, trunc(num * 1024 * 1024), :mb}
          :error -> :error
        end

      String.ends_with?(upper_input, "KB") ->
        num_part = String.slice(input, 0..-3//1)

        case parse_number(num_part) do
          {:ok, num} -> {:ok, trunc(num * 1024), :kb}
          :error -> :error
        end

      String.ends_with?(upper_input, "B") ->
        num_part = String.slice(input, 0..-2//1)

        case parse_number(num_part) do
          {:ok, num} -> {:ok, trunc(num), :b}
          :error -> :error
        end

      true ->
        # No unit specified, treat as bytes
        case parse_number(input) do
          {:ok, num} -> {:ok, trunc(num), :b}
          :error -> :error
        end
    end
  end

  # Parse number that could be integer or float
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

  # Parse time_range from URL params, with default fallback
  defp parse_time_range("custom", _default), do: :custom
  defp parse_time_range(nil, default), do: default
  defp parse_time_range("", default), do: default

  defp parse_time_range(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {num, ""} when num > 0 -> num
      _ -> default
    end
  end

  defp parse_time_range(value, _default) when is_integer(value) and value > 0, do: value
  defp parse_time_range(_, default), do: default

  # Parse pause param from URL params
  defp parse_pause_param(nil), do: false
  defp parse_pause_param(""), do: false
  defp parse_pause_param("true"), do: true
  defp parse_pause_param("false"), do: false
  defp parse_pause_param(value) when is_boolean(value), do: value
  defp parse_pause_param(_), do: false

  # Calculate date range based on time_range value and custom dates
  # Returns {from_date, to_date} tuple
  defp calculate_date_range(:custom, date_from, date_to, timezone) do
    from_date = parse_datetime(date_from, timezone)
    to_date = parse_datetime(date_to, timezone)
    {from_date, to_date}
  end

  defp calculate_date_range(time_range_minutes, _date_from, _date_to, _timezone)
       when is_integer(time_range_minutes) do
    now = DateTime.utc_now()
    from_date = DateTime.add(now, -time_range_minutes, :minute)
    {from_date, now}
  end

  defp calculate_date_range(_, _, _, _), do: {nil, nil}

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

  # Apply size comparison with tolerance for unit-based equality
  defp apply_size_filter(actual_size, operator, target_size, unit) do
    case operator do
      :> ->
        actual_size > target_size

      :>= ->
        actual_size >= target_size

      :< ->
        actual_size < target_size

      :<= ->
        actual_size <= target_size

      :== ->
        # For equality with units, apply tolerance based on the unit's precision
        case unit do
          :kb ->
            # For KB, tolerance is ±512 bytes (half a KB)
            abs(actual_size - target_size) <= 512

          :mb ->
            # For MB, tolerance is ±512KB
            abs(actual_size - target_size) <= 512 * 1024

          :gb ->
            # For GB, tolerance is ±512MB  
            abs(actual_size - target_size) <= 512 * 1024 * 1024

          _ ->
            # For bytes or no unit, exact match
            actual_size == target_size
        end
    end
  end

  defp count_active_filters(filters) do
    filters
    |> Enum.count(fn
      {"methods", methods} when is_list(methods) -> length(methods) > 0
      # Don't count row_limit as an active filter
      {"row_limit", _} -> false
      {_key, value} -> value != nil and value != ""
    end)
  end

  defp count_active_ws_message_filters(filters) do
    filters
    |> Enum.count(fn
      # Don't count row_limit or time_range as active filters
      {"row_limit", _} -> false
      {"time_range", _} -> false
      # "all" is default for direction and message_type
      {"direction", "all"} -> false
      {"message_type", "all"} -> false
      {_key, value} -> value != nil and value != ""
    end)
  end

  defp count_active_rules_filters(filters) do
    filters
    |> Enum.count(fn
      # "all" is default for status
      {"status", "all"} -> false
      {_key, value} -> value != nil and value != ""
    end)
  end

  defp count_active_ws_session_filters(filters) do
    filters
    |> Enum.count(fn
      # "all" is default for status
      {"status", "all"} -> false
      {_key, value} -> value != nil and value != ""
    end)
  end

  defp apply_rules_filters(query, filters) do
    query
    |> apply_rule_name_filter(filters["rule_name"])
    |> apply_host_filter(filters["host"])
    |> apply_method_filter(filters["method"])
    |> apply_status_filter(filters["status"])
    |> apply_path_filter(filters["path"])
  end

  defp apply_rule_name_filter(query, nil), do: query
  defp apply_rule_name_filter(query, ""), do: query

  defp apply_rule_name_filter(query, rule_name) do
    # Use exists() to filter on relationship field
    Ash.Query.filter(query, exists(routing_rule, contains(name, ^rule_name)))
  end

  defp apply_host_filter(query, nil), do: query
  defp apply_host_filter(query, ""), do: query

  defp apply_host_filter(query, host) do
    Ash.Query.filter(query, contains(original_url, ^host))
  end

  defp apply_method_filter(query, nil), do: query
  defp apply_method_filter(query, ""), do: query

  defp apply_method_filter(query, method) do
    Ash.Query.filter(query, method == ^method)
  end

  defp apply_status_filter(query, nil), do: query
  defp apply_status_filter(query, ""), do: query
  defp apply_status_filter(query, "all"), do: query

  defp apply_status_filter(query, "success") do
    Ash.Query.filter(query, success == true)
  end

  defp apply_status_filter(query, "error") do
    Ash.Query.filter(query, success == false)
  end

  defp apply_path_filter(query, nil), do: query
  defp apply_path_filter(query, ""), do: query

  defp apply_path_filter(query, path) do
    Ash.Query.filter(query, contains(original_url, ^path))
  end

  defp apply_ws_session_filters(query, filters) do
    query
    |> apply_ws_url_filter(filters["url"])
    |> apply_ws_status_filter(filters["status"])
    |> apply_ws_upstream_host_filter(filters["upstream_host"])
  end

  defp apply_ws_url_filter(query, nil), do: query
  defp apply_ws_url_filter(query, ""), do: query

  defp apply_ws_url_filter(query, url) do
    Ash.Query.filter(query, contains(upstream_url, ^url))
  end

  defp apply_ws_status_filter(query, nil), do: query
  defp apply_ws_status_filter(query, ""), do: query
  defp apply_ws_status_filter(query, "all"), do: query

  defp apply_ws_status_filter(query, "active") do
    Ash.Query.filter(query, status in ["connecting", "connected"])
  end

  defp apply_ws_status_filter(query, "disconnected") do
    Ash.Query.filter(query, status == "closed")
  end

  # Catch-all for invalid status values (e.g., HTTP status codes from other tabs)
  defp apply_ws_status_filter(query, _invalid), do: query

  defp apply_ws_upstream_host_filter(query, nil), do: query
  defp apply_ws_upstream_host_filter(query, ""), do: query

  defp apply_ws_upstream_host_filter(query, upstream_host) do
    Ash.Query.filter(query, contains(upstream_host, ^upstream_host))
  end

  # Check if a WebSocket session passes all filters (for broadcast filtering)
  defp ws_session_passes_filters?(session, filters) do
    url_match = ws_session_url_matches?(session, filters["url"])
    status_match = ws_session_status_matches?(session, filters["status"])
    host_match = ws_session_host_matches?(session, filters["upstream_host"])

    url_match and status_match and host_match
  end

  defp ws_session_url_matches?(_session, nil), do: true
  defp ws_session_url_matches?(_session, ""), do: true

  defp ws_session_url_matches?(session, url_filter) do
    upstream_url = Map.get(session, :upstream_url) || ""
    String.contains?(String.downcase(upstream_url), String.downcase(url_filter))
  end

  defp ws_session_status_matches?(_session, nil), do: true
  defp ws_session_status_matches?(_session, ""), do: true
  defp ws_session_status_matches?(_session, "all"), do: true

  defp ws_session_status_matches?(session, "active") do
    status = Map.get(session, :status) || ""
    status in ["connecting", "connected"]
  end

  defp ws_session_status_matches?(session, "disconnected") do
    status = Map.get(session, :status) || ""
    status == "closed"
  end

  defp ws_session_status_matches?(_session, _invalid), do: true

  defp ws_session_host_matches?(_session, nil), do: true
  defp ws_session_host_matches?(_session, ""), do: true

  defp ws_session_host_matches?(session, host_filter) do
    upstream_host = Map.get(session, :upstream_host) || ""
    String.contains?(String.downcase(upstream_host), String.downcase(host_filter))
  end

  # Check if an SSL error passes all filters (for broadcast filtering)
  defp ssl_error_passes_filters?(error, filters, date_range) do
    host_match = ssl_error_host_matches?(error, filters["host"])
    message_match = ssl_error_message_matches?(error, filters["message"])
    direction_match = ssl_error_direction_matches?(error, filters["direction"])
    date_match = ssl_error_date_matches?(error, date_range)

    host_match and message_match and direction_match and date_match
  end

  defp ssl_error_host_matches?(_error, nil), do: true
  defp ssl_error_host_matches?(_error, ""), do: true

  defp ssl_error_host_matches?(error, host_filter) do
    host = Map.get(error, :host) || ""
    String.contains?(String.downcase(host), String.downcase(host_filter))
  end

  defp ssl_error_message_matches?(_error, nil), do: true
  defp ssl_error_message_matches?(_error, ""), do: true

  defp ssl_error_message_matches?(error, message_filter) do
    error_message = Map.get(error, :error_message) || ""
    String.contains?(String.downcase(error_message), String.downcase(message_filter))
  end

  defp ssl_error_direction_matches?(_error, nil), do: true
  defp ssl_error_direction_matches?(_error, ""), do: true

  defp ssl_error_direction_matches?(error, "upstream") do
    direction = Map.get(error, :error_direction)
    direction == :upstream
  end

  defp ssl_error_direction_matches?(error, "client_handshake") do
    direction = Map.get(error, :error_direction)
    direction == :client_handshake
  end

  defp ssl_error_direction_matches?(_error, _invalid), do: true

  defp ssl_error_date_matches?(_error, nil), do: true
  defp ssl_error_date_matches?(_error, {nil, nil}), do: true

  defp ssl_error_date_matches?(error, {from_date, to_date}) do
    # Get the timestamp from the error
    timestamp = Map.get(error, :created_at) || Map.get(error, :timestamp)

    cond do
      is_nil(timestamp) ->
        # If no timestamp, allow the error through
        true

      from_date && to_date ->
        # Both dates provided - check if timestamp is within range
        DateTime.compare(timestamp, from_date) in [:gt, :eq] &&
          DateTime.compare(timestamp, to_date) in [:lt, :eq]

      from_date ->
        # Only from_date provided
        DateTime.compare(timestamp, from_date) in [:gt, :eq]

      to_date ->
        # Only to_date provided
        DateTime.compare(timestamp, to_date) in [:lt, :eq]

      true ->
        # No valid date range
        true
    end
  end

  # Check if a rule execution passes all filters (for broadcast filtering)
  defp rule_execution_passes_filters?(execution, filters, date_range) do
    rule_name_match = rule_execution_name_matches?(execution, filters["rule_name"])
    host_match = rule_execution_host_matches?(execution, filters["host"])
    method_match = rule_execution_method_matches?(execution, filters["method"])
    status_match = rule_execution_status_matches?(execution, filters["status"])
    path_match = rule_execution_path_matches?(execution, filters["path"])
    date_match = rule_execution_date_matches?(execution, date_range)

    rule_name_match and host_match and method_match and status_match and path_match and date_match
  end

  defp rule_execution_name_matches?(_execution, nil), do: true
  defp rule_execution_name_matches?(_execution, ""), do: true

  defp rule_execution_name_matches?(execution, name_filter) do
    # Check if routing_rule is loaded and has a name
    case Map.get(execution, :routing_rule) do
      %{name: rule_name} when is_binary(rule_name) ->
        String.contains?(String.downcase(rule_name), String.downcase(name_filter))

      _ ->
        # If rule not loaded, can't filter by name, so pass it through
        true
    end
  end

  defp rule_execution_host_matches?(_execution, nil), do: true
  defp rule_execution_host_matches?(_execution, ""), do: true

  defp rule_execution_host_matches?(execution, host_filter) do
    original_url = Map.get(execution, :original_url) || ""
    String.contains?(String.downcase(original_url), String.downcase(host_filter))
  end

  defp rule_execution_method_matches?(_execution, nil), do: true
  defp rule_execution_method_matches?(_execution, ""), do: true

  defp rule_execution_method_matches?(execution, method_filter) do
    method = Map.get(execution, :method) || ""
    String.downcase(method) == String.downcase(method_filter)
  end

  defp rule_execution_status_matches?(_execution, nil), do: true
  defp rule_execution_status_matches?(_execution, ""), do: true
  defp rule_execution_status_matches?(_execution, "all"), do: true

  defp rule_execution_status_matches?(execution, "success") do
    success = Map.get(execution, :success)
    success == true
  end

  defp rule_execution_status_matches?(execution, "error") do
    success = Map.get(execution, :success)
    success == false
  end

  defp rule_execution_status_matches?(_execution, _invalid), do: true

  defp rule_execution_path_matches?(_execution, nil), do: true
  defp rule_execution_path_matches?(_execution, ""), do: true

  defp rule_execution_path_matches?(execution, path_filter) do
    original_url = Map.get(execution, :original_url) || ""
    String.contains?(String.downcase(original_url), String.downcase(path_filter))
  end

  defp rule_execution_date_matches?(_execution, nil), do: true
  defp rule_execution_date_matches?(_execution, {nil, nil}), do: true

  defp rule_execution_date_matches?(execution, {from_date, to_date}) do
    # Get the timestamp from the execution
    timestamp = Map.get(execution, :created_at) || Map.get(execution, :timestamp)

    cond do
      is_nil(timestamp) ->
        # If no timestamp, allow the execution through
        true

      from_date && to_date ->
        # Both dates provided - check if timestamp is within range
        DateTime.compare(timestamp, from_date) in [:gt, :eq] &&
          DateTime.compare(timestamp, to_date) in [:lt, :eq]

      from_date ->
        # Only from_date provided
        DateTime.compare(timestamp, from_date) in [:gt, :eq]

      to_date ->
        # Only to_date provided
        DateTime.compare(timestamp, to_date) in [:lt, :eq]

      true ->
        # No valid date range
        true
    end
  end

  # Check if a passthrough host passes all filters (for broadcast filtering)
  defp passthrough_host_passes_filters?(host_entry, host_filter, protocol_filter, date_range) do
    host_match = passthrough_host_matches?(host_entry, host_filter)
    protocol_match = passthrough_protocol_matches?(host_entry, protocol_filter)
    date_match = passthrough_host_date_matches?(host_entry, date_range)

    host_match and protocol_match and date_match
  end

  defp passthrough_host_matches?(_host_entry, nil), do: true
  defp passthrough_host_matches?(_host_entry, ""), do: true

  defp passthrough_host_matches?(host_entry, host_filter) do
    host = Map.get(host_entry, :host) || ""
    String.contains?(String.downcase(host), String.downcase(host_filter))
  end

  defp passthrough_protocol_matches?(_host_entry, nil), do: true
  defp passthrough_protocol_matches?(_host_entry, ""), do: true
  defp passthrough_protocol_matches?(_host_entry, "all"), do: true

  defp passthrough_protocol_matches?(host_entry, protocol_filter) do
    types = Map.get(host_entry, :types, [])

    case String.downcase(protocol_filter) do
      "http" ->
        :http_passthrough in types

      "https" ->
        :https_passthrough in types or :https_fallback in types

      _ ->
        true
    end
  end

  defp passthrough_host_date_matches?(_host_entry, nil), do: true
  defp passthrough_host_date_matches?(_host_entry, {nil, nil}), do: true

  defp passthrough_host_date_matches?(host_entry, {from_date, to_date}) do
    # Get the timestamp from the host entry (last_seen)
    timestamp = Map.get(host_entry, :last_seen)

    cond do
      is_nil(timestamp) ->
        # If no timestamp, allow the host through
        true

      from_date && to_date ->
        # Both dates provided - check if timestamp is within range
        DateTime.compare(timestamp, from_date) in [:gt, :eq] &&
          DateTime.compare(timestamp, to_date) in [:lt, :eq]

      from_date ->
        # Only from_date provided
        DateTime.compare(timestamp, from_date) in [:gt, :eq]

      to_date ->
        # Only to_date provided
        DateTime.compare(timestamp, to_date) in [:lt, :eq]

      true ->
        # No valid date range
        true
    end
  end

  # Validate row limit is within acceptable range
  defp validate_row_limit(row_limit_str) when is_binary(row_limit_str) do
    case Integer.parse(row_limit_str) do
      {limit, ""} when limit > 0 and limit <= 50 ->
        {:ok, limit}

      {limit, ""} when limit > 50 ->
        {:error, "Row limit cannot exceed 50"}

      {_limit, ""} ->
        {:error, "Row limit must be at least 1"}

      _ ->
        {:error, "Row limit must be a valid number"}
    end
  end

  defp validate_row_limit(""), do: {:ok, 500}
  defp validate_row_limit(nil), do: {:ok, 500}

  # Masking functions for sensitive data

  defp clean_filter_params(filters) when is_map(filters) do
    filters
    |> Enum.map(fn
      {key, ""} -> {key, ""}
      {key, nil} -> {key, ""}
      {"methods", methods} when is_list(methods) -> {"methods", methods}
      {"methods", _} -> {"methods", []}
      {key, value} when is_binary(value) -> {key, String.trim(value)}
      {key, value} -> {key, value}
    end)
    |> Map.new()
  end

  defp clean_filter_params(filters), do: filters

  # URL parameter handling functions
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

    default_filters
    |> Map.merge(%{
      "all" => params["all"] || "",
      "id" => params["id"] || "",
      "methods" => methods,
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
      "row_limit" => params["row_limit"] || "10"
    })
    |> clean_filter_params()
  end

  defp load_ws_session_filters_from_params(params, default_filters) do
    default_filters
    |> Map.merge(%{
      "url" => params["url"] || "",
      "status" => params["status"] || "all",
      "upstream_host" => params["upstream_host"] || ""
    })
  end

  defp load_ws_message_filters_from_params(params, default_filters) do
    default_filters
    |> Map.merge(%{
      "session_id" => params["session_id"] || "",
      "url" => params["url"] || "",
      "direction" => params["direction"] || "all",
      "message_type" => params["message_type"] || "all",
      "payload" => params["payload"] || "",
      "size_min" => params["size_min"] || "",
      "size_max" => params["size_max"] || "",
      "row_limit" => params["row_limit"] || "20"
    })
  end

  defp filters_to_url_params(filters) do
    filters
    |> Enum.filter(fn
      # Skip empty lists (methods or any other list fields)
      {_key, list} when is_list(list) -> length(list) > 0
      # Skip default row limit
      {"row_limit", "10"} -> false
      {_key, ""} -> false
      {_key, nil} -> false
      {_key, _value} -> true
    end)
    |> Enum.into(%{})
  end

  defp ws_session_filters_to_url_params(filters) do
    filters
    |> Enum.filter(fn
      {_key, ""} -> false
      {_key, nil} -> false
      {"status", "all"} -> false
      {_key, _value} -> true
    end)
    |> Enum.into(%{})
  end

  defp ws_message_filters_to_url_params(filters) do
    filters
    |> Enum.filter(fn
      {_key, ""} -> false
      {_key, nil} -> false
      {"direction", "all"} -> false
      {"message_type", "all"} -> false
      # time_range is handled globally
      {"time_range", _} -> false
      # default row limit
      {"row_limit", "20"} -> false
      {_key, _value} -> true
    end)
    |> Enum.into(%{})
  end

  defp error_filters_to_url_params(filters) do
    filters
    |> Enum.filter(fn
      {_key, ""} -> false
      {_key, nil} -> false
      {_key, _value} -> true
    end)
    |> Enum.into(%{})
  end

  # Build current URI for navbar link preservation
  defp empty_hosts_data do
    %{
      hosts: [],
      total_count: 0,
      page: 1,
      per_page: 20,
      total_pages: 1,
      host_filter: "",
      protocol_filter: ""
    }
  end

  defp merge_hosts_data_filters(hosts_data, host_filter, protocol_filter, reason_filter \\ "") do
    # If hosts_data is nil or doesn't have the required structure, use empty defaults
    base_data =
      if is_map(hosts_data) && Map.has_key?(hosts_data, :total_count),
        do: hosts_data,
        else: empty_hosts_data()

    base_data
    |> Map.put(:host_filter, host_filter)
    |> Map.put(:protocol_filter, protocol_filter)
    |> Map.put(:reason_filter, reason_filter)
  end

  defp build_current_uri(params) when is_map(params) do
    if map_size(params) > 0 do
      # Convert list values to comma-separated strings for URI encoding
      # Filter out empty string values to keep URL clean (but keep important false values)
      normalized_params =
        params
        |> Enum.map(fn
          {key, value} when is_list(value) -> {key, Enum.join(value, ",")}
          {key, value} -> {key, value}
        end)
        |> Enum.reject(fn
          # Keep stats_collapsed even when "false"
          {"stats_collapsed", _value} -> false
          # Keep filters_collapsed even when "false"
          {"filters_collapsed", _value} -> false
          # Keep paused even when "false"
          {"paused", _value} -> false
          # Remove other empty values
          {_key, value} -> value == ""
        end)
        |> Enum.into(%{})

      if map_size(normalized_params) > 0 do
        "/monitor?" <> URI.encode_query(normalized_params)
      else
        "/monitor"
      end
    else
      "/monitor"
    end
  end

  defp build_monitor_path_with_tab(socket, tab) do
    # Get existing URL params and update monitor_tab
    url_params = Map.put(socket.assigns.url_params, "monitor_tab", tab)

    build_current_uri(url_params)
  end

  # Load data for a specific tab
  defp load_tab_data(socket, "passthrough") do
    if socket.assigns.current_tenant_id do
      # Calculate time_range_minutes from custom dates if applicable
      time_range_minutes =
        if socket.assigns.time_range == :custom do
          {from_date, to_date} =
            calculate_date_range(
              :custom,
              socket.assigns[:date_from],
              socket.assigns[:date_to],
              socket.assigns[:timezone] || "UTC"
            )

          if from_date && to_date do
            DateTime.diff(to_date, from_date, :minute)
          else
            5
          end
        else
          socket.assigns.time_range
        end

      stats =
        PassthroughStatsCollector.get_stats_for_time_range(
          socket.assigns.current_tenant_id,
          time_range_minutes
        )

      socket =
        socket
        |> assign(:passthrough_stats, stats)
        |> assign(:hosts_loading, true)
        |> assign(:passthrough_hosts_map, %{})
        |> stream(:passthrough_hosts, [], reset: true)

      send(self(), :load_hosts_data)
      socket
    else
      socket
    end
  end

  defp load_tab_data(socket, "applied_rules") do
    if socket.assigns.current_tenant_id do
      load_rule_executions(socket)
    else
      socket
    end
  end

  defp load_tab_data(socket, "websocket") do
    if socket.assigns.current_tenant_id do
      Logger.info("[Tab Switch] Loading WebSocket data for websocket tab")
      socket = load_websocket_data(socket)
      Logger.info("[Tab Switch] WebSocket data loaded successfully")
      Process.send_after(self(), :check_websocket_stream, 1000)
      socket
    else
      socket
    end
  end

  defp load_tab_data(socket, "websocket_messages") do
    if socket.assigns.current_tenant_id do
      Logger.info("[Tab Switch] Loading WebSocket messages for websocket_messages tab")
      filters = socket.assigns.ws_message_filters
      current_user = socket.assigns.current_user
      socket = load_websocket_messages(socket, filters, current_user)
      Logger.info("[Tab Switch] WebSocket messages loaded successfully")
      socket
    else
      socket
    end
  end

  defp load_tab_data(socket, "errors") do
    Logger.info("[Tab Switch] Loading errors for errors tab")

    # Calculate time_range_minutes for custom date ranges
    time_range_minutes =
      if socket.assigns.errors_time_range == :custom do
        {from_date, to_date} =
          calculate_date_range(
            :custom,
            socket.assigns[:date_from],
            socket.assigns[:date_to],
            socket.assigns[:timezone] || "UTC"
          )

        if from_date && to_date do
          DateTime.diff(to_date, from_date, :minute)
        else
          5
        end
      else
        socket.assigns.errors_time_range
      end

    # Get total error count (status >= 400)
    total_count =
      count_error_exchanges(
        time_range_minutes,
        socket.assigns.error_filters,
        socket.assigns.current_user
      )

    # Load first page of errors
    errors =
      load_error_exchanges(
        time_range_minutes,
        socket.assigns.error_filters,
        socket.assigns.current_user,
        page: 1,
        per_page: socket.assigns[:errors_per_page] || 20
      )

    Logger.info("[Tab Switch] Loaded #{length(errors)} errors out of #{total_count} total")

    socket
    |> assign(:errors_total_count, total_count)
    |> assign(:errors_page, 1)
    |> assign(:errors_per_page, socket.assigns[:errors_per_page] || 20)
    |> stream(:error_exchanges, errors, reset: true)
    |> assign(:errors_displayed_count, length(errors))
  end

  defp load_tab_data(socket, "recorded") do
    Logger.info("[Tab Switch] Loading recorded traffic for Recorded Traffic tab")

    # Calculate date range for queries
    {from_date, to_date} =
      calculate_date_range(
        socket.assigns.recorded_time_range,
        socket.assigns.date_from,
        socket.assigns.date_to,
        socket.assigns.timezone
      )

    # Get total recorded exchanges count
    total_count =
      count_http_exchanges_with_date_range(
        from_date,
        to_date,
        socket.assigns.current_user
      )

    # Load first page of recorded exchanges with current filters
    exchanges =
      load_http_exchanges_with_date_range(
        from_date,
        to_date,
        socket.assigns.filters || %{},
        socket.assigns.current_user,
        page: 1,
        per_page: socket.assigns[:recorded_per_page] || 20
      )

    Logger.info(
      "[Tab Switch] Loaded #{length(exchanges)} recorded exchanges out of #{total_count} total"
    )

    socket
    |> assign(:recorded_total_count, total_count)
    |> assign(:recorded_page, 1)
    |> assign(:recorded_per_page, socket.assigns[:recorded_per_page] || 20)
    |> stream(:http_exchanges, exchanges, reset: true)
    |> assign(:displayed_count, length(exchanges))
  end

  defp load_tab_data(socket, "ssl_errors") do
    Logger.info("[Tab Switch] Loading certificate errors for SSL Errors tab")

    # Calculate time_range_minutes for custom date ranges
    time_range_minutes =
      if socket.assigns.errors_time_range == :custom do
        {from_date, to_date} =
          calculate_date_range(
            :custom,
            socket.assigns[:date_from],
            socket.assigns[:date_to],
            socket.assigns[:timezone] || "UTC"
          )

        if from_date && to_date do
          DateTime.diff(to_date, from_date, :minute)
        else
          5
        end
      else
        socket.assigns.errors_time_range
      end

    # Get total SSL error count
    total_count =
      count_error_exchanges(
        time_range_minutes,
        socket.assigns.error_filters,
        socket.assigns.current_user
      )

    # Load first page of SSL errors
    errors =
      load_error_exchanges(
        time_range_minutes,
        socket.assigns.error_filters,
        socket.assigns.current_user,
        page: 1,
        per_page: socket.assigns[:errors_per_page] || 20
      )

    Logger.info("[Tab Switch] Loaded #{length(errors)} SSL errors out of #{total_count} total")

    socket
    |> assign(:errors_total_count, total_count)
    |> assign(:errors_page, 1)
    |> assign(:errors_per_page, socket.assigns[:errors_per_page] || 20)
    |> stream(:error_exchanges, errors, reset: true)
    |> assign(:errors_displayed_count, length(errors))
  end

  defp load_tab_data(socket, _tab) do
    # No special data loading needed for other tabs
    socket
  end

  # Helper to get settings
  defp get_proxy_user_name(exchange) do
    case Map.get(exchange, :proxy_user) do
      %{display_name: display_name} when is_binary(display_name) -> display_name
      %{username: username} when is_binary(username) -> username
      _ -> "Unknown"
    end
  end

  # Format memory size for display
  defp format_memory(bytes) when is_integer(bytes) do
    cond do
      bytes >= 1_073_741_824 -> "#{Float.round(bytes / 1_073_741_824, 2)} GB"
      bytes >= 1_048_576 -> "#{Float.round(bytes / 1_048_576, 2)} MB"
      bytes >= 1024 -> "#{Float.round(bytes / 1024, 2)} KB"
      true -> "#{bytes} B"
    end
  end

  defp format_memory(_), do: "0 KB"

  # Parse memory value in MB from string like "50.5 MB"
  defp parse_memory_mb(memory_str) do
    case Regex.run(~r/^([\d.]+)\s*MB/, memory_str) do
      [_, value] ->
        case Float.parse(value) do
          {num, _} -> num
          _ -> 0.0
        end

      _ ->
        0.0
    end
  end

  # Get body size from record based on storage type

  # Helper functions for download functionality

  defp find_record_by_id_and_type_from_db(record_id, "request", current_user) do
    # Try to get from HttpExchange table
    tenant_id = current_user && current_user.current_tenant_id
    actor = current_user || :system

    opts = [
      actor: actor,
      authorize?: current_user != nil
    ]

    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    case Ash.get(HttpExchange, record_id, opts) do
      {:ok, exchange} ->
        # Return request portion
        %{
          id: exchange.id,
          text_body: exchange.request_text_body,
          binary_body: exchange.request_binary_body,
          storage_type: exchange.request_storage_type,
          body_file_path: exchange.request_body_file_path,
          content_type: exchange.request_content_type
        }

      _ ->
        nil
    end
  end

  defp find_record_by_id_and_type_from_db(record_id, "response", current_user) do
    # Try to get from HttpExchange table
    tenant_id = current_user && current_user.current_tenant_id
    actor = current_user || :system

    opts = [
      actor: actor,
      authorize?: current_user != nil
    ]

    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    case Ash.get(HttpExchange, record_id, opts) do
      {:ok, exchange} ->
        # Return response portion
        %{
          id: exchange.id,
          text_body: exchange.response_text_body,
          binary_body: exchange.response_binary_body,
          storage_type: exchange.response_storage_type,
          body_file_path: exchange.response_body_file_path,
          content_type: exchange.response_content_type
        }

      _ ->
        nil
    end
  end

  defp find_record_by_id_and_type_from_db(record_id, "unknown", current_user) do
    # When type is unknown, get the full exchange record
    tenant_id = current_user && current_user.current_tenant_id
    actor = current_user || :system

    opts = [
      actor: actor,
      authorize?: current_user != nil
    ]

    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    case Ash.get(HttpExchange, record_id, opts) do
      {:ok, exchange} ->
        # Return the full exchange so we can determine the body type
        exchange

      _ ->
        nil
    end
  end

  defp find_record_by_id_and_type_from_db(record_id, "websocket_message", current_user) do
    # Get WebSocket message
    tenant_id = current_user && current_user.current_tenant_id
    actor = current_user || :system

    opts = [
      actor: actor,
      authorize?: current_user != nil
    ]

    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    case Ash.get(ReactiveProxy.Proxy.WebSocketMessage, record_id, opts) do
      {:ok, message} ->
        # Return message in a format compatible with body display
        %{
          id: message.id,
          payload_text: message.payload_text,
          payload_binary: message.payload_binary,
          payload_preview: message.payload_preview,
          payload_storage_type: message.payload_storage_type
        }

      _ ->
        nil
    end
  end

  defp find_record_by_id_and_type_from_db(_record_id, _type, _current_user), do: nil

  # Helper to find a request by ID for response updates

  # Check if an exchange passes all current filters
  defp passes_all_filters(exchange, filters, date_range) do
    [exchange]
    |> filter_by_id(filters["id"])
    |> filter_by_all(filters["all"])
    |> filter_by_methods(filters["methods"])
    |> filter_by_status(filters["status"])
    |> filter_by_protocol(filters["protocol"])
    |> filter_by_client_protocol(filters["client_protocol"])
    |> filter_by_url(filters["url"])
    |> filter_by_query_params(filters["query_params"])
    |> filter_by_headers(filters["headers"])
    |> filter_by_body(filters["body"])
    |> filter_by_response_time(filters["response_time_min"], filters["response_time_max"])
    |> filter_by_request_body_size(filters["request_body_size"])
    |> filter_by_response_body_size(filters["response_body_size"])
    |> filter_by_date_range(date_range)
    |> length() > 0
  end

  # Helper to get an exchange from the database
  defp get_exchange_from_db(row_id, current_user) do
    tenant_id = current_user && current_user.current_tenant_id
    actor = current_user || :system

    opts = [
      actor: actor,
      authorize?: current_user != nil
    ]

    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    case Ash.get(HttpExchange, row_id, opts) do
      {:ok, exchange} ->
        # Load proxy_user relationship
        load_opts = opts

        exchange =
          case Ash.load(
                 exchange,
                 [
                   :proxy_user,
                   :applied_rule_ids,
                   :compiled_rules_version,
                   :rule_evaluation_time_us,
                   :rule_evaluation_mode
                 ],
                 load_opts
               ) do
            {:ok, loaded} -> loaded
            _ -> exchange
          end

        # Return the flat exchange structure directly
        {:ok, exchange}

      _ ->
        {:error, :not_found}
    end
  end

  # Helper function to fetch full details for an expanded row
  defp maybe_fetch_row_details(socket, row_id) do
    # Fetch full details for the HTTP exchange - don't use select so we get ALL fields
    tenant_id = socket.assigns[:current_user] && socket.assigns.current_user.current_tenant_id
    actor = socket.assigns[:current_user] || :system

    opts = [
      actor: actor,
      authorize?: socket.assigns[:current_user] != nil
    ]

    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    case Ash.get(HttpExchange, row_id, opts) do
      {:ok, exchange} ->
        # Load the proxy_user relationship if needed
        load_opts = [
          actor: actor,
          authorize?: socket.assigns[:current_user] != nil
        ]

        load_opts = if tenant_id, do: Keyword.put(load_opts, :tenant, tenant_id), else: load_opts

        # Load proxy_user and all body fields explicitly, including routing rule metrics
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
                 :query_params,
                 :compiled_rules_version,
                 :rule_evaluation_time_us,
                 :rule_evaluation_mode,
                 :request_body_decompressed,
                 :response_body_decompressed,
                 :test_executed,
                 :executed_test_id,
                 :test_execution_id,
                 :test_assertion_failed
               ],
               load_opts
             ) do
          {:ok, loaded_exchange} ->
            # Pass the exchange directly, just add expanded state
            # CRITICAL: Preserve the row_id for broadcast exchanges
            # For broadcast exchanges, row_id != exchange.id (it's temp_request_id)
            # We must preserve it so LiveView can find the DOM element
            detailed_exchange =
              loaded_exchange
              |> Map.put(:expanded, true)
              |> Map.put(:proxy_user_name, get_proxy_user_name(loaded_exchange))
              |> Map.put(:row_id, row_id)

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

  # Load recent rule executions for the applied_rules tab
  defp load_rule_executions(socket) do
    tenant_id = socket.assigns.current_tenant_id
    rules_time_range = socket.assigns[:rules_time_range] || 5
    current_user = socket.assigns[:current_user]
    page = socket.assigns[:rules_page] || 1
    per_page = socket.assigns[:rules_per_page] || 20
    filters = socket.assigns[:rules_filters] || %{}

    # Calculate time_range_minutes from custom dates if applicable
    time_range_minutes =
      if rules_time_range == :custom do
        {from_date, to_date} =
          calculate_date_range(
            :custom,
            socket.assigns[:date_from],
            socket.assigns[:date_to],
            socket.assigns[:timezone] || "UTC"
          )

        if from_date && to_date do
          DateTime.diff(to_date, from_date, :minute)
        else
          5
        end
      else
        rules_time_range
      end

    if tenant_id && current_user do
      try do
        # Use the minutes-based action for better granularity
        query =
          ReactiveProxy.RoutingRules.RuleExecution
          |> Ash.Query.for_read(:recent_executions_minutes, %{
            tenant_id: tenant_id,
            minutes: time_range_minutes
          })
          |> Ash.Query.load(:routing_rule)
          |> apply_rules_filters(filters)

        # First get total count
        count_query = query

        total_count =
          case Ash.count(count_query, actor: current_user, tenant: tenant_id) do
            {:ok, count} -> count
            _ -> 0
          end

        # Add pagination
        offset = (page - 1) * per_page

        paginated_query =
          query
          |> Ash.Query.offset(offset)
          |> Ash.Query.limit(per_page)

        # Pass the current_user as actor and set tenant for authorization
        case Ash.read(paginated_query, actor: current_user, tenant: tenant_id) do
          {:ok, executions} ->
            require Logger

            Logger.info(
              "Loaded #{length(executions)} rule executions for page #{page} (total: #{total_count})"
            )

            socket
            |> assign(:rules_total_count, total_count)
            |> stream(:rule_executions, executions, reset: true)

          {:error, error} ->
            require Logger
            Logger.error("Failed to load rule executions: #{inspect(error)}")
            socket
        end
      rescue
        e ->
          require Logger
          Logger.error("Failed to load rule executions: #{inspect(e)}")
          socket
      end
    else
      socket
    end
  end

  # WebSocket helper functions
  defp load_websocket_data(socket, _opts \\ []) do
    tenant_id = socket.assigns.current_tenant_id
    ws_time_range = socket.assigns[:ws_time_range] || 5
    page = socket.assigns[:ws_page] || 1
    per_page = socket.assigns[:ws_per_page] || 20
    filters = socket.assigns[:ws_session_filters] || %{}

    # Calculate date range (handle custom date range)
    {from_date, to_date} =
      if ws_time_range == :custom do
        calculate_date_range(
          :custom,
          socket.assigns[:date_from],
          socket.assigns[:date_to],
          socket.assigns[:timezone] || "UTC"
        )
      else
        start_time = DateTime.add(DateTime.utc_now(), -ws_time_range * 60, :second)
        {start_time, nil}
      end

    # Use from_date for backward compatibility with existing Ash query
    start_time = from_date || DateTime.add(DateTime.utc_now(), -5 * 60, :second)

    # Build base query with time range filter
    base_query =
      WebSocketSession
      |> Ash.Query.new()
      |> Ash.Query.filter(connected_at > ^start_time)
      |> then(fn query ->
        if to_date do
          Ash.Query.filter(query, connected_at <= ^to_date)
        else
          query
        end
      end)
      |> Ash.Query.sort(connected_at: :desc)
      |> apply_ws_session_filters(filters)

    # Get total count for pagination
    total_count =
      base_query
      |> Ash.count!(tenant: tenant_id, authorize?: false)

    # Calculate offset for pagination
    offset = (page - 1) * per_page

    # Load paginated sessions
    sessions =
      base_query
      |> Ash.Query.limit(per_page)
      |> Ash.Query.offset(offset)
      |> Ash.read!(tenant: tenant_id, authorize?: false)

    Logger.info(
      "[WebSocket Tab] Loading #{length(sessions)} sessions (page #{page}, #{per_page} per page, time_range: #{inspect(ws_time_range)}) for tenant #{tenant_id}"
    )

    Logger.debug("WebSocket sessions: #{inspect(Enum.map(sessions, & &1.session_id))}")

    # Calculate statistics using database aggregation (efficient - no need to load all sessions)
    stats = calculate_websocket_stats_from_db(tenant_id, from_date, to_date, filters)

    # ALWAYS reset the stream, just like load_rule_executions does
    socket
    |> assign(:ws_stats, stats)
    |> assign(:ws_total_count, total_count)
    |> assign(:ws_sessions_empty, Enum.empty?(sessions))
    |> stream(:websocket_sessions, sessions, reset: true)
  end

  defp calculate_websocket_stats_from_db(tenant_id, from_date, to_date, filters) do
    # Use Ecto directly for efficient database aggregation
    import Ecto.Query
    alias ReactiveProxy.Repo

    # Convert tenant_id to binary UUID for Ecto
    {:ok, tenant_id_binary} = Ecto.UUID.dump(tenant_id)

    # Convert DateTime to NaiveDateTime for database comparison
    # The database stores connected_at as timestamp without timezone
    from_date_naive = if from_date, do: DateTime.to_naive(from_date), else: nil
    to_date_naive = if to_date, do: DateTime.to_naive(to_date), else: nil

    # Build base query with time range
    base_query =
      from ws in "websocket_sessions",
        where: ws.tenant_id == ^tenant_id_binary

    # Apply date range filters
    base_query =
      if from_date_naive do
        from ws in base_query, where: ws.connected_at > ^from_date_naive
      else
        base_query
      end

    base_query =
      if to_date_naive do
        from ws in base_query, where: ws.connected_at <= ^to_date_naive
      else
        base_query
      end

    # Apply filters if any
    query = apply_ws_session_filters_to_ecto_query(base_query, filters)

    # Get all stats in a single efficient database query
    {total, active, sent, received} =
      query
      |> select([ws], {
        count(ws.id),
        fragment("COUNT(*) FILTER (WHERE status IN (?, ?))", "connecting", "connected"),
        sum(ws.messages_sent),
        sum(ws.messages_received)
      })
      |> Repo.one!()

    # Convert Decimal to integer for sums (PostgreSQL sum returns Decimal)
    messages_sent = if sent, do: Decimal.to_integer(sent), else: 0
    messages_received = if received, do: Decimal.to_integer(received), else: 0

    %{
      total_sessions: total || 0,
      active_sessions: active || 0,
      messages_sent: messages_sent,
      messages_received: messages_received
    }
  end

  defp apply_ws_session_filters_to_ecto_query(query, filters) do
    # Apply the same filters as apply_ws_session_filters but for Ecto queries
    import Ecto.Query

    query
    |> then(fn q ->
      case filters["upstream_host"] do
        host when is_binary(host) and host != "" ->
          from ws in q, where: ilike(ws.upstream_host, ^"%#{host}%")

        _ ->
          q
      end
    end)
    |> then(fn q ->
      case filters["status"] do
        status when is_binary(status) and status != "" and status != "all" ->
          from ws in q, where: ws.status == ^status

        _ ->
          q
      end
    end)
  end

  # Load WebSocket messages with filters
  defp load_websocket_messages(socket, filters, current_user) do
    tenant_id = socket.assigns.current_tenant_id

    if !tenant_id do
      Logger.warning("No tenant_id available for loading WebSocket messages")
      socket
    else
      do_load_websocket_messages(socket, filters, current_user, tenant_id)
    end
  end

  defp do_load_websocket_messages(socket, filters, current_user, tenant_id) do
    try do
      # Get pagination parameters
      page = socket.assigns[:ws_messages_page] || 1
      per_page = socket.assigns[:ws_messages_per_page] || 20

      # Get time range from filters to limit sessions (handle custom date range)
      {cutoff, time_range_desc} =
        case filters["time_range"] do
          "custom" ->
            # Use custom date range from filters or socket assigns
            date_from = filters["date_from"] || socket.assigns[:date_from]
            date_to = filters["date_to"] || socket.assigns[:date_to]

            {from_date, _to_date} =
              calculate_date_range(
                :custom,
                date_from,
                date_to,
                socket.assigns[:timezone] || "UTC"
              )

            {from_date || DateTime.add(DateTime.utc_now(), -5 * 60, :second), "custom"}

          time_range when is_binary(time_range) and time_range != "" ->
            minutes = String.to_integer(time_range)
            {DateTime.add(DateTime.utc_now(), -minutes * 60, :second), "#{minutes} minutes"}

          _ ->
            minutes = socket.assigns[:time_range] || 1440

            if is_integer(minutes) do
              {DateTime.add(DateTime.utc_now(), -minutes * 60, :second), "#{minutes} minutes"}
            else
              {DateTime.add(DateTime.utc_now(), -1440 * 60, :second), "1440 minutes (default)"}
            end
        end

      # Get timezone for date filtering
      timezone = socket.assigns[:timezone] || "UTC"

      # Build base query using JOIN instead of IN clause with session IDs
      # Filter messages by joining with sessions table and applying time range filter there
      count_query =
        ReactiveProxy.Proxy.WebSocketMessage
        |> Ash.Query.filter(session.connected_at > ^cutoff or session.disconnected_at > ^cutoff)

      # Apply message filters to count query
      count_query = apply_ws_message_filters(count_query, filters, timezone)

      # Get total count
      total_count =
        Ash.count!(count_query, actor: current_user, authorize?: false, tenant: tenant_id)

      Logger.info(
        "[WS Messages] Found #{total_count} messages for tenant #{tenant_id} within last #{time_range_desc}"
      )

      # If no messages, return empty result
      if total_count == 0 do
        Logger.warning("[WS Messages] No messages found for tenant, returning empty")

        socket
        |> assign(:ws_messages_total_count, 0)
        |> assign(:ws_messages_displayed_count, 0)
        |> stream(:ws_messages_stream, [], reset: true)
      else
        # Calculate offset for pagination
        offset = (page - 1) * per_page

        # Build paginated query with JOIN
        query =
          ReactiveProxy.Proxy.WebSocketMessage
          |> Ash.Query.sort(timestamp: :desc)
          |> Ash.Query.limit(per_page)
          |> Ash.Query.offset(offset)
          |> Ash.Query.filter(session.connected_at > ^cutoff or session.disconnected_at > ^cutoff)
          |> Ash.Query.load(:session)

        # Apply message filters
        query = apply_ws_message_filters(query, filters, timezone)

        Logger.info(
          "[WS Messages] Executing query with filters: #{inspect(filters)}, page: #{page}, per_page: #{per_page}"
        )

        # Execute query
        case Ash.read(query, actor: current_user, authorize?: false, tenant: tenant_id) do
          {:ok, messages} ->
            Logger.info(
              "[WS Messages] Loaded #{length(messages)} messages (page #{page} of #{ceil(total_count / per_page)})"
            )

            # Add expanded flag to each message
            messages_with_state =
              Enum.map(messages, fn msg ->
                Map.put(msg, :expanded, false)
              end)

            socket
            |> assign(:ws_messages_total_count, total_count)
            |> assign(:ws_messages_displayed_count, length(messages))
            |> stream(:ws_messages_stream, messages_with_state, reset: true)

          {:error, error} ->
            Logger.error("Failed to load WebSocket messages: #{inspect(error)}")
            socket
        end
      end
    rescue
      e ->
        Logger.error("Failed to load WebSocket messages: #{inspect(e)}")
        socket
    end
  end

  # Apply filters to WebSocket message query
  defp apply_ws_message_filters(query, filters, timezone \\ "UTC") do
    query
    |> filter_ws_by_session_id(filters["session_id"])
    |> filter_ws_by_url(filters["url"])
    |> filter_ws_by_direction(filters["direction"])
    |> filter_ws_by_message_type(filters["message_type"])
    |> filter_ws_by_time_range(filters["time_range"])
    |> filter_ws_by_custom_date_range(
      filters["date_from"],
      filters["date_to"],
      timezone
    )
    |> filter_ws_by_payload(filters["payload"])
    |> filter_ws_by_size(filters["size_min"], filters["size_max"])
  end

  defp filter_ws_by_session_id(query, search_id) when is_binary(search_id) and search_id != "" do
    # Support partial match on session_id (cast UUID to text for LIKE operation)
    Ash.Query.filter(query, fragment("?::text LIKE ?", session_id, ^"%#{search_id}%"))
  end

  defp filter_ws_by_session_id(query, _), do: query

  defp filter_ws_by_url(query, url_search) when is_binary(url_search) and url_search != "" do
    # Filter by session's upstream_url using ILIKE for case-insensitive partial match
    Ash.Query.filter(query, contains(session.upstream_url, ^url_search))
  end

  defp filter_ws_by_url(query, _), do: query

  defp filter_ws_by_direction(query, direction)
       when direction in ["client_to_server", "server_to_client"] do
    Ash.Query.filter(query, direction == ^direction)
  end

  defp filter_ws_by_direction(query, _), do: query

  defp filter_ws_by_message_type(query, "all"), do: query

  defp filter_ws_by_message_type(query, message_type)
       when is_binary(message_type) and message_type != "" do
    Ash.Query.filter(query, message_type == ^message_type)
  end

  defp filter_ws_by_message_type(query, _), do: query

  defp filter_ws_by_time_range(query, "custom"), do: query

  defp filter_ws_by_time_range(query, time_range_str)
       when is_binary(time_range_str) and time_range_str != "" do
    minutes = String.to_integer(time_range_str)
    cutoff = DateTime.utc_now() |> DateTime.add(-minutes * 60, :second)
    Ash.Query.filter(query, timestamp > ^cutoff)
  rescue
    _ -> query
  end

  defp filter_ws_by_time_range(query, _), do: query

  # Apply custom date range filter to WebSocket messages
  defp filter_ws_by_custom_date_range(query, date_from, date_to, timezone)
       when is_binary(date_from) and date_from != "" and is_binary(date_to) and date_to != "" do
    {from_date, to_date} = calculate_date_range(:custom, date_from, date_to, timezone)

    if from_date && to_date do
      Ash.Query.filter(query, timestamp >= ^from_date and timestamp <= ^to_date)
    else
      query
    end
  end

  defp filter_ws_by_custom_date_range(query, _, _, _), do: query

  defp filter_ws_by_payload(query, search) when is_binary(search) and search != "" do
    Ash.Query.filter(query, contains(payload_preview, ^search))
  end

  defp filter_ws_by_payload(query, _), do: query

  defp filter_ws_by_size(query, min_str, max_str) do
    query
    |> filter_ws_by_min_size(min_str)
    |> filter_ws_by_max_size(max_str)
  end

  defp filter_ws_by_min_size(query, min_str) when is_binary(min_str) and min_str != "" do
    min = String.to_integer(min_str)
    Ash.Query.filter(query, payload_size >= ^min)
  rescue
    _ -> query
  end

  defp filter_ws_by_min_size(query, _), do: query

  defp filter_ws_by_max_size(query, max_str) when is_binary(max_str) and max_str != "" do
    max = String.to_integer(max_str)
    Ash.Query.filter(query, payload_size <= ^max)
  rescue
    _ -> query
  end

  defp filter_ws_by_max_size(query, _), do: query

  defp format_duration(%{connected_at: connected_at, disconnected_at: nil} = _session)
       when not is_nil(connected_at) do
    seconds = DateTime.diff(DateTime.utc_now(), connected_at)
    format_seconds(seconds)
  end

  defp format_duration(%{connected_at: connected_at, disconnected_at: disconnected_at})
       when not is_nil(connected_at) and not is_nil(disconnected_at) do
    seconds = DateTime.diff(disconnected_at, connected_at)
    format_seconds(seconds)
  end

  defp format_duration(_), do: "-"

  defp format_seconds(seconds) when seconds < 60, do: "#{seconds}s"

  defp format_seconds(seconds) when seconds < 3600 do
    minutes = div(seconds, 60)
    secs = rem(seconds, 60)
    "#{minutes}m #{secs}s"
  end

  defp format_seconds(seconds) do
    hours = div(seconds, 3600)
    minutes = div(rem(seconds, 3600), 60)
    "#{hours}h #{minutes}m"
  end

  defp format_bytes(nil), do: "0 B"
  defp format_bytes(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_bytes(bytes) when bytes < 1024 * 1024, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_bytes(bytes), do: "#{Float.round(bytes / (1024 * 1024), 2)} MB"

  defp format_timestamp(nil, _timezone), do: "-"

  defp format_timestamp(timestamp, timezone) do
    case DateTime.shift_zone(timestamp, timezone) do
      {:ok, shifted} ->
        Calendar.strftime(shifted, "%Y-%m-%d %H:%M:%S")

      {:error, _} ->
        Calendar.strftime(timestamp, "%Y-%m-%d %H:%M:%S UTC")
    end
  end

  defp get_timezone_abbreviation(timezone) do
    case DateTime.now(timezone) do
      {:ok, datetime} ->
        Calendar.strftime(datetime, "%Z")

      {:error, _} ->
        # Fallback to extracting city name if timezone lookup fails
        timezone
        |> String.split("/")
        |> List.last()
        |> String.replace("_", " ")
    end
  end

  defp strip_query_params(url) when is_binary(url) do
    case String.split(url, "?", parts: 2) do
      [base_url, _query] -> base_url
      [base_url] -> base_url
    end
  end

  defp strip_query_params(_), do: ""

  # StreamBuffer helper functions

  defp streams_for_tab(tab, socket) do
    # Get tenant_id to build tenant-specific stream types
    tenant_id = socket.assigns.current_tenant.id

    tenant_id_str =
      case tenant_id do
        <<_::128>> -> Ecto.UUID.cast!(tenant_id)
        str when is_binary(str) -> str
      end

    # Map tabs to their relevant base stream types, then make them tenant-specific
    base_streams =
      case tab do
        "recorded" ->
          ["http_exchanges"]

        "websocket" ->
          ["websocket_messages"]

        "websocket_messages" ->
          ["websocket_messages"]

        "ssl_errors" ->
          ["certificate_errors"]

        "applied_rules" ->
          ["rule_executions"]

        "passthrough" ->
          ["passthrough_stats"]

        _ ->
          Logger.warning("[ProxyMonitor] Unknown tab '#{tab}', not subscribing to any streams")
          []
      end

    # Convert to tenant-specific stream types
    Enum.map(base_streams, fn base ->
      String.to_atom("#{base}_tenant_#{tenant_id_str}")
    end)
  end

  # StreamBuffer batch processing functions (T029)

  # Extract base stream type from tenant-specific stream type for routing
  defp process_stream_batch(socket, stream_type, batch) when is_atom(stream_type) do
    base_type =
      stream_type
      |> Atom.to_string()
      |> String.split("_tenant_")
      |> List.first()
      |> String.to_atom()

    process_stream_batch_by_type(socket, base_type, batch)
  end

  defp process_stream_batch_by_type(socket, :http_exchanges, batch) do
    # Process each message in the batch directly
    Enum.reduce(batch.messages, socket, fn message, acc_socket ->
      case message do
        {:new_request, request} ->
          # Process request directly (extract core logic)
          process_new_request(acc_socket, request)

        {:new_exchange, temp_request_id, exchange} ->
          # Process exchange directly
          process_new_exchange(acc_socket, temp_request_id, exchange)

        _ ->
          acc_socket
      end
    end)
  end

  defp process_stream_batch_by_type(socket, :websocket_messages, batch) do
    # Process WebSocket messages - for now queue them since processing logic is complex
    # TODO: Extract and optimize WebSocket message processing
    Enum.each(batch.messages, fn message ->
      case message do
        {:websocket_message_created, ws_message} ->
          send(self(), {:websocket_message_created, ws_message})

        _ ->
          :ok
      end
    end)

    socket
  end

  defp process_stream_batch_by_type(socket, :certificate_errors, batch) do
    # Process certificate errors - queue for now
    Enum.each(batch.messages, fn message ->
      case message do
        {:certificate_error_created, error} ->
          send(self(), {:certificate_error_created, error})

        _ ->
          :ok
      end
    end)

    socket
  end

  defp process_stream_batch_by_type(socket, :rule_executions, batch) do
    # Process rule executions - queue for now
    Enum.each(batch.messages, fn message ->
      case message do
        {:rule_execution, execution} ->
          send(self(), {:rule_execution, execution})

        _ ->
          :ok
      end
    end)

    socket
  end

  defp process_stream_batch_by_type(socket, :passthrough_stats, batch) do
    # Process passthrough stats - queue for now
    Enum.each(batch.messages, fn message ->
      case message do
        {:passthrough_stats_update, stats} ->
          send(self(), {:passthrough_stats_update, stats})

        {:passthrough_host_update, host_data} ->
          send(self(), {:passthrough_host_update, host_data})

        _ ->
          :ok
      end
    end)

    socket
  end

  defp process_stream_batch_by_type(socket, :rate_limit_stats, batch) do
    # Process rate limit stats - update stats directly
    Enum.reduce(batch.messages, socket, fn message, acc_socket ->
      case message do
        {:mode_changed, data} ->
          update_rate_limit_stats(acc_socket, data)

        {:auto_resumed, data} ->
          update_rate_limit_stats(acc_socket, data)

        {:manual_override, data} ->
          update_rate_limit_stats(acc_socket, data)

        _ ->
          acc_socket
      end
    end)
  end

  # Update rate limit stats from StreamBuffer messages
  defp update_rate_limit_stats(socket, data) do
    # Data contains: traffic_type, mode, counters
    current_stats = socket.assigns.rate_limit_stats

    updated_stats =
      case data.traffic_type do
        :http ->
          %{
            current_stats
            | http: data.counters,
              http_mode: data.mode
          }

        :websocket ->
          %{
            current_stats
            | websocket: data.counters,
              websocket_mode: data.mode
          }
      end

    assign(socket, :rate_limit_stats, updated_stats)
  end

  # Extract core processing logic for direct calling from batch
  defp process_new_request(socket, request_or_id) do
    # Update message counter
    socket = update(socket, :message_count, &(&1 + 1))

    # Skip if paused, wrong tab, or wrong page
    cond do
      socket.assigns.paused ->
        update(socket, :dropped_messages, &(&1 + 1))

      socket.assigns.active_tab != "recorded" ->
        socket

      socket.assigns.recorded_page != 1 ->
        update(socket, :new_messages_count, &(&1 + 1))

      true ->
        # Process the request - ensure it has all required fields for filtering and display
        request =
          case request_or_id do
            %{id: id, method: _method, url: _url} = req ->
              # Full request - ensure all required fields exist
              # Add row_id=id so complete exchange can match via row_id
              req
              |> Map.put_new(:status_code, nil)
              |> Map.put_new(:expanded, false)
              |> Map.put_new(:response_time_ms, nil)
              |> Map.put_new(:requested_at, Map.get(req, :timestamp) || DateTime.utc_now())
              # Set row_id for DOM tracking
              |> Map.put(:row_id, id)

            %{id: id} ->
              # Minimal request - add all required fields
              %{
                id: id,
                # Set row_id for DOM tracking
                row_id: id,
                method: Map.get(request_or_id, :method, "GET"),
                url: Map.get(request_or_id, :url, ""),
                status_code: nil,
                requested_at: Map.get(request_or_id, :requested_at, DateTime.utc_now()),
                response_time_ms: nil,
                client_ip: Map.get(request_or_id, :client_ip),
                rules_applied: Map.get(request_or_id, :rules_applied, false),
                applied_rule_ids: Map.get(request_or_id, :applied_rule_ids, []),
                request_headers: Map.get(request_or_id, :request_headers),
                query_params: Map.get(request_or_id, :query_params),
                tenant_id: Map.get(request_or_id, :tenant_id),
                expanded: false
              }

            _ ->
              # Unknown format - ensure status_code and expanded exist
              request_or_id
              |> Map.put_new(:status_code, nil)
              |> Map.put_new(:expanded, false)
              # Set row_id for DOM tracking
              |> Map.put(:row_id, Map.get(request_or_id, :id))
          end

        # Calculate date range for filtering
        date_range =
          calculate_date_range(
            socket.assigns.recorded_time_range,
            socket.assigns.date_from,
            socket.assigns.date_to,
            socket.assigns.timezone
          )

        # Check if request passes filters before inserting
        if passes_all_filters(request, socket.assigns.filters, date_range) do
          socket
          |> stream_insert(:http_exchanges, request, at: 0, limit: @page_size)
          |> update(:displayed_count, &min(&1 + 1, @page_size))
        else
          # Request filtered out - don't insert
          socket
        end
    end
  end

  defp process_new_exchange(socket, temp_request_id, exchange) do
    Logger.debug(
      "[ProxyMonitor] process_new_exchange called - exchange_id: #{exchange.id}, temp_request_id: #{inspect(temp_request_id)}, test_executed: #{Map.get(exchange, :test_executed, false)}"
    )

    # Skip if paused, wrong tab, or wrong page
    cond do
      socket.assigns.paused ->
        Logger.debug("[ProxyMonitor] Skipping - paused")
        socket

      socket.assigns.active_tab != "recorded" ->
        Logger.debug("[ProxyMonitor] Skipping - wrong tab: #{socket.assigns.active_tab}")
        socket

      socket.assigns.recorded_page != 1 ->
        Logger.debug("[ProxyMonitor] Skipping - wrong page: #{socket.assigns.recorded_page}")
        socket

      true ->
        # Keep exchange.id as the real database ID, add row_id for LiveView DOM tracking
        # - exchange.id = real database ID (for filtering, display, and API)
        # - row_id = temp_request_id (for LiveView DOM tracking - prevents flicker)
        updated_exchange =
          exchange
          # Use temp ID for DOM row tracking
          |> Map.put(:row_id, temp_request_id)
          |> Map.put(:expanded, MapSet.member?(socket.assigns.expanded_rows, temp_request_id))

        # Keep exchange.id as the REAL database ID!

        # Calculate date range for filtering
        date_range =
          calculate_date_range(
            socket.assigns.recorded_time_range,
            socket.assigns.date_from,
            socket.assigns.date_to,
            socket.assigns.timezone
          )

        # Check filters against the real database ID (exchange.id)
        if passes_all_filters(updated_exchange, socket.assigns.filters, date_range) do
          Logger.debug(
            "[ProxyMonitor] Inserting exchange into stream - test_executed: #{Map.get(updated_exchange, :test_executed)}, executed_test_id: #{inspect(Map.get(updated_exchange, :executed_test_id))}"
          )

          Logger.debug("[ProxyMonitor] Exchange keys: #{inspect(Map.keys(updated_exchange))}")

          # For mocked exchanges (where temp_request_id == exchange.id), there's no pending request
          # so we need to insert at position 0 instead of trying to update a non-existent row
          # Compare as strings since exchange.id might be Ash UUID and temp_request_id is string
          is_mocked = to_string(temp_request_id) == to_string(exchange.id)

          socket =
            if is_mocked do
              Logger.debug("[ProxyMonitor] Mocked exchange - inserting at top")

              socket
              |> stream_insert(:http_exchanges, updated_exchange, at: 0, limit: @page_size)
            else
              # Normal exchange - update the existing pending request row
              socket
              |> stream_insert(:http_exchanges, updated_exchange, limit: @page_size)
            end

          socket
        else
          Logger.debug("[ProxyMonitor] Exchange filtered out")
          # Remove the temporary request since the complete exchange doesn't pass filters
          # Note: still need to delete by id since the initial request used id
          stream_delete(socket, :http_exchanges, %{id: temp_request_id})
        end
    end
  end

  # Helper to normalize tenant_id to string for comparison
  defp normalize_tenant_id(nil), do: nil
  defp normalize_tenant_id(<<_::128>> = binary_uuid), do: Ecto.UUID.cast!(binary_uuid)
  defp normalize_tenant_id(str) when is_binary(str), do: str
end
