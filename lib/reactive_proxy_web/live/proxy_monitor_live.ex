defmodule ReactiveProxyWeb.ProxyMonitorLive do
  @moduledoc """
  LiveView for monitoring proxy requests and responses in real-time.
  Displays streaming requests/responses with visual linking.
  """

  use ReactiveProxyWeb, :live_view
  require Logger
  require Ash.Query

  alias ReactiveProxy.Proxy.PassthroughStatsCollector
  alias ReactiveProxy.RateLimiting.RateLimitChecker
  alias ReactiveProxy.RateLimiting.RateLimitManager
  alias ReactiveProxy.Settings

  # Shared helper modules
  alias ReactiveProxyWeb.ProxyMonitor.FilterHelpers
  alias ReactiveProxyWeb.ProxyMonitor.Shared.FormatHelpers
  alias ReactiveProxyWeb.ProxyMonitor.UrlHelpers

  import ReactiveProxyWeb.NotificationHelpers

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  # Telemetry event prefixes
  @telemetry_prefix [:reactive_proxy, :live_view, :proxy_monitor]
  @health_check_interval 5_000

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
    rate_limit_stats = load_rate_limit_stats(tenant_id)

    mask_headers = Settings.get_mask_headers(tenant_id)
    mask_query_params = Settings.get_mask_query_params(tenant_id)

    # Load filters from URL params using shared defaults
    filters = load_filters_from_params(params, FilterHelpers.default_http_filters())

    # Read time_range from URL, default to 5 minutes
    time_range = parse_time_range(Map.get(params, "time_range"), 5)

    # Read custom date range from URL params
    date_from = Map.get(params, "date_from", "")
    date_to = Map.get(params, "date_to", "")

    # Read active tab from URL params, default to "recorded"
    active_tab = Map.get(params, "monitor_tab", "recorded")

    # Parse collapsed statistics state (applies to all panels)
    stats_collapsed = parse_pause_param(Map.get(params, "stats_collapsed"))

    # Parse filters collapsed state
    filters_collapsed = parse_pause_param(Map.get(params, "monitor_filters_collapsed"))

    # Parse paused state from URL
    paused = parse_pause_param(Map.get(params, "paused"))

    # Store all URL params for building current_uri
    url_params =
      build_url_params(
        params,
        active_tab,
        time_range,
        stats_collapsed,
        filters_collapsed,
        paused,
        date_from,
        date_to
      )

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
      |> assign(:filters, filters)
      |> assign(:paused, paused)
      |> assign(:pending_updates, 0)
      |> assign(:auto_pause_enabled, auto_pause_enabled)
      |> assign(:timezone, timezone)
      |> assign(:masking_enabled, true)
      |> assign(:mask_headers, mask_headers)
      |> assign(:mask_query_params, mask_query_params)
      # Time range and date params passed to all tabs for initialization
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:circuit_breaker_open, false)
      |> assign(:message_count, 0)
      |> assign(:mount_time, System.system_time(:millisecond))
      |> assign(:last_health_check_time, System.system_time(:millisecond))
      |> assign(:message_rate, 0.0)
      |> assign(:dropped_messages, 0)
      |> assign(:message_queue_len, 0)
      |> assign(:memory_usage, "0 KB")
      |> assign(:active_tab, active_tab)
      |> assign(:stats_collapsed, stats_collapsed)
      |> assign(:filters_collapsed, filters_collapsed)
      |> assign(:time_range, time_range)
      |> assign(:rules_filters, FilterHelpers.default_rules_filters())
      |> assign(:ws_session_filters, FilterHelpers.default_ws_session_filters())
      |> assign(:ws_message_filters, FilterHelpers.default_ws_message_filters())

    socket =
      if connected?(socket) do
        reconnect = detect_reconnect(socket)
        Process.send_after(self(), :monitor_health, @health_check_interval)

        socket
        |> subscribe_to_streams(tenant_id)
        |> assign(:mount_count, (socket.assigns[:mount_count] || 0) + 1)
        |> assign(:is_reconnect, reconnect)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Handle URL parameter changes from push_patch
    filters = load_filters_from_params(params, FilterHelpers.default_http_filters())

    # Check for tab parameter change
    new_tab = Map.get(params, "monitor_tab", "recorded")
    tab_changed = new_tab != socket.assigns.active_tab

    # Check for time_range parameter change
    new_time_range = parse_time_range(Map.get(params, "time_range"), 5)
    time_range_changed = new_time_range != socket.assigns.time_range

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
    new_filters_collapsed = parse_pause_param(Map.get(params, "monitor_filters_collapsed"))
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
      |> Map.put("monitor_filters_collapsed", to_string(new_filters_collapsed))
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

    # Always assign url_params early so later apply_* functions have access to the latest params
    socket = assign(socket, :url_params, url_params)

    socket =
      apply_http_filters_update(socket, filters_changed, filters, url_params)

    socket =
      apply_tab_change(socket, tab_changed, new_tab, url_params)

    time_range_opts = %{
      new_time_range: new_time_range,
      new_date_from: new_date_from,
      new_date_to: new_date_to,
      url_params: url_params
    }

    socket =
      apply_time_range_update(
        socket,
        time_range_changed or date_range_changed,
        time_range_opts
      )

    socket =
      maybe_handle_pause_changed(socket, pause_changed, new_paused)

    socket =
      maybe_handle_stats_collapsed_changed(
        socket,
        stats_collapsed_changed,
        new_stats_collapsed,
        url_params
      )

    socket =
      maybe_handle_filters_collapsed_changed(
        socket,
        filters_collapsed_changed,
        new_filters_collapsed,
        url_params
      )

    # Check for applied rules filter parameter changes (rules_ prefix avoids conflicts)
    rules_filters = %{
      "rule_name" => Map.get(params, "rules_rule_name", Map.get(params, "rule_name", "")),
      "host" => Map.get(params, "rules_host", ""),
      "method" => Map.get(params, "rules_method", ""),
      "status" => Map.get(params, "rules_status", "all"),
      "path" => Map.get(params, "rules_path", "")
    }

    rules_filters_changed = rules_filters != socket.assigns.rules_filters
    socket = apply_rules_filters_update(socket, rules_filters_changed, rules_filters)

    # Check for passthrough filter parameter changes
    socket = apply_passthrough_filters_update(socket, params)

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
    # NOTE: We never pass paused: true to StreamBuffer - parent tracks pending_updates internally
    ReactiveProxy.StreamBuffer.subscribe(
      tenant_streams,
      self(),
      active_tab: socket.assigns.active_tab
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

  def handle_info({:passthrough_stats_update, %{current: _stats, timestamp: _timestamp}}, socket) do
    # Forward to PassthroughTab if we're on that tab (component owns its own stats)
    if socket.assigns.active_tab == "passthrough" and socket.assigns.current_tenant_id do
      # Calculate time_range_minutes from custom dates if applicable
      time_range_minutes =
        get_time_range_minutes(
          socket.assigns.time_range,
          socket.assigns[:date_from],
          socket.assigns[:date_to],
          socket.assigns[:timezone]
        )

      # Fetch stats for the selected time range
      stats =
        PassthroughStatsCollector.get_stats_for_time_range(
          socket.assigns.current_tenant_id,
          time_range_minutes
        )

      send_update(ReactiveProxyWeb.ProxyMonitor.PassthroughTab,
        id: "passthrough-tab",
        passthrough_stats_update: stats
      )
    end

    {:noreply, socket}
  end

  # Consolidated WebSocket session handlers - both events do the same work
  def handle_info({event, session}, socket)
      when event in [:websocket_session_created, :websocket_session_updated] do
    # Forward to WebSocketTab if we're on that tab and tenant matches
    # WebSocketTab handles its own pause state and filtering via session_passes_filters?
    if should_handle_ws_session?(socket, session) do
      send_update(ReactiveProxyWeb.ProxyMonitor.WebSocketTab,
        id: "websocket-tab",
        websocket_session: session
      )
    end

    {:noreply, socket}
  end

  # Consolidated simple URL params handlers - just merge and push_patch
  def handle_info({tab, {:url_params_changed, params}}, socket)
      when tab in [:ssl_errors_tab, :passthrough_tab, :applied_rules_tab] do
    url_params = Map.merge(socket.assigns.url_params, params)
    {:noreply, push_patch(socket, to: build_current_uri(url_params))}
  end

  def handle_info({:ssl_errors_tab, {:error_filters_changed, _filters}}, socket) do
    # Filters are managed by the component, just acknowledge
    {:noreply, socket}
  end

  # Consolidated pause handler - all tabs use global pause state
  # NOTE: We do NOT pause StreamBuffer; parent tracks pending_updates internally
  @pause_events [
    :recorded_pause_changed,
    :ssl_errors_pause_changed,
    :passthrough_pause_changed,
    :applied_rules_pause_changed,
    :websocket_pause_changed,
    :websocket_messages_pause_changed
  ]

  def handle_info({event, paused}, socket) when event in @pause_events do
    # All tabs share the same pause logic - update URL and reset pending when unpausing
    url_params = Map.put(socket.assigns.url_params, "paused", to_string(paused))
    path = build_current_uri(url_params)

    socket =
      socket
      |> assign(:paused, paused)
      |> assign(:pending_updates, if(paused, do: socket.assigns.pending_updates, else: 0))
      |> assign(:url_params, url_params)
      |> push_patch(to: path)

    {:noreply, socket}
  end

  # Consolidated toggle handlers - all tabs use the same toggle logic
  @toggle_events [:toggle_filters, :toggle_stats]

  def handle_info({_tab, {toggle_event, _}}, socket) when toggle_event in @toggle_events do
    {:noreply, elem(handle_event(Atom.to_string(toggle_event), %{}, socket), 1)}
  end

  # PassthroughTab settings handlers (url_params_changed consolidated above)
  @passthrough_actions %{
    record_passthrough_host: "record_passthrough_host",
    record_passthrough_domain: "record_passthrough_domain"
  }

  def handle_info({:passthrough_tab, {action, params}}, socket)
      when is_map_key(@passthrough_actions, action) do
    event_name = Map.fetch!(@passthrough_actions, action)
    {:noreply, elem(handle_event(event_name, params, socket), 1)}
  end

  # Complex URL params handlers - filter specific keys before merging
  @tab_filter_keys %{
    websocket_tab: ~w(url status upstream_host time_range date_from date_to),
    websocket_messages_tab:
      ~w(session_id url direction message_type payload size_min size_max row_limit),
    recorded_tab:
      ~w(all id methods status protocol client_protocol url query_params headers body response_time_min response_time_max request_body_size response_body_size time_range date_from date_to)
  }

  def handle_info({tab, {:url_params_changed, params}}, socket)
      when is_map_key(@tab_filter_keys, tab) do
    filter_keys = Map.fetch!(@tab_filter_keys, tab)

    url_params =
      socket.assigns.url_params
      |> Enum.reject(fn {key, _value} -> key in filter_keys end)
      |> Enum.into(%{})
      |> Map.merge(params)

    current_uri = build_current_uri(url_params)

    socket =
      socket
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> push_patch(to: current_uri, replace: true)

    {:noreply, socket}
  end

  def handle_info({:websocket_tab, {:view_ws_messages, params}}, socket) do
    {:noreply, elem(handle_event("view_ws_messages", params, socket), 1)}
  end

  def handle_info({:recorded_tab, {:clear_filters_storage, _}}, socket) do
    {:noreply, push_event(socket, "clear_filters_storage", %{})}
  end

  # NOTE: recorded_pause_changed is handled by the consolidated @pause_events handler above

  # Consolidated debounced filter forwarding handlers
  @debounced_filter_ids %{
    apply_recorded_filters: "recorded-tab",
    apply_ws_session_filters: "websocket-tab",
    apply_ws_message_filters: "websocket-messages-tab"
  }

  def handle_info({event, module, filters}, socket)
      when is_map_key(@debounced_filter_ids, event) do
    id = Map.fetch!(@debounced_filter_ids, event)
    send_update(module, id: id, apply_filters: filters)
    {:noreply, socket}
  end

  # Note: ignore_host, download_body, create_mock_from_exchange, create_spy_from_exchange,
  # show_response_modal handlers removed - RecordedTab handles these directly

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
        dropped_messages: socket.assigns.dropped_messages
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
          RateLimitChecker.get_current_stats(tenant_id, :http)

        websocket_stats =
          RateLimitChecker.get_current_stats(tenant_id, :websocket)

        http_mode = RateLimitManager.get_mode(tenant_id, :http)

        websocket_mode =
          RateLimitManager.get_mode(tenant_id, :websocket)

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
    memory_formatted = format_memory(memory)

    # Send stats to RecordedTab if it's active
    if socket.assigns.active_tab == "recorded" do
      send_update(ReactiveProxyWeb.ProxyMonitor.RecordedTab,
        id: "recorded-tab",
        stats_update: %{
          message_rate: rate,
          message_queue_len: queue_len,
          memory_usage: memory_formatted,
          dropped_messages: socket.assigns.dropped_messages,
          rate_limit_stats: rate_limit_stats,
          circuit_breaker_open: socket.assigns.circuit_breaker_open
        }
      )
    end

    {:noreply,
     socket
     |> assign(:message_rate, rate)
     |> assign(:message_queue_len, queue_len)
     |> assign(:memory_usage, memory_formatted)
     |> assign(:rate_limit_stats, rate_limit_stats)
     # Reset counter for next period
     |> assign(:message_count, 0)
     # Track when we last checked
     |> assign(:last_health_check_time, now)}
  end

  # WebSocket session helpers
  defp should_handle_ws_session?(socket, session) do
    session_tenant_id = normalize_tenant_id(session.tenant_id)
    current_tenant_id = normalize_tenant_id(socket.assigns.current_tenant_id)

    socket.assigns.active_tab == "websocket" and
      not is_nil(current_tenant_id) and
      session_tenant_id == current_tenant_id
  end

  # Stream/buffer management functions removed - tabs handle their own streams and filtering
  # (ws session/message streaming, cert error streaming, buffered message processing,
  # flush_proxy_messages, memory reset, circuit breaker functions)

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
    # 1. Update the paused assign
    # 2. Notify StreamBuffer of the pause state change
    url_params = Map.put(socket.assigns.url_params, "paused", to_string(new_paused_state))
    path = build_current_uri(url_params)

    {:noreply, push_patch(socket, to: path)}
  end

  # Note: toggle_errors_pause removed - SSLErrorsTab handles its own pause state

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
      Map.put(
        socket.assigns.url_params,
        "monitor_filters_collapsed",
        to_string(new_filters_collapsed)
      )

    path = build_current_uri(url_params)

    {:noreply, push_patch(socket, to: path)}
  end

  # Note: Many event handlers have been moved to tab components. Each tab component
  # (RecordedTab, AppliedRulesTab, PassthroughTab, WebSocketTab, WebSocketMessagesTab, SSLErrorsTab)
  # now handles its own filters, pagination, time ranges, and row expansion/collapse.

  # Tab component mapping for row expansion events
  @row_expansion_tabs %{
    "recorded" => {ReactiveProxyWeb.ProxyMonitor.RecordedTab, "recorded-tab"},
    "websocket" => {ReactiveProxyWeb.ProxyMonitor.WebSocketTab, "websocket-tab"},
    "ws_messages" => {ReactiveProxyWeb.ProxyMonitor.WebSocketMessagesTab, "ws-messages-tab"},
    "ssl_errors" => {ReactiveProxyWeb.ProxyMonitor.SSLErrorsTab, "ssl-errors-tab"},
    "applied_rules" => {ReactiveProxyWeb.ProxyMonitor.AppliedRulesTab, "applied-rules-tab"}
  }

  # Consolidated row/rule expansion handlers
  def handle_event("client_expanded_row", %{"id" => row_id}, socket) do
    forward_row_event(socket.assigns.active_tab, :expand_row, row_id)
    {:noreply, socket}
  end

  def handle_event("client_collapsed_row", %{"id" => row_id}, socket) do
    forward_row_event(socket.assigns.active_tab, :collapse_row, row_id)
    {:noreply, socket}
  end

  def handle_event("client_expanded_rule", %{"id" => row_id}, socket) do
    forward_row_event("applied_rules", :expand_row, row_id)
    {:noreply, socket}
  end

  def handle_event("client_collapsed_rule", %{"id" => row_id}, socket) do
    forward_row_event("applied_rules", :collapse_row, row_id)
    {:noreply, socket}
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

    # Tab components handle their own time range changes via their own events
    # This handler is for global time_range assignment and URL sync only
    socket =
      socket
      |> assign(:time_range, time_range)
      |> assign(:url_params, updated_params)
      |> assign(:current_uri, current_uri)
      |> push_patch(to: current_uri)

    {:noreply, socket}
  end

  # add_host_to_ignore and ignore_domain moved to RecordedTab

  # SSL verification handlers moved to RecordedTab (skip_ssl_verification_host/domain)
  # record_passthrough_host and record_passthrough_domain moved to PassthroughTab
  # download_body, create_mock, create_assertion, create_probe, show_raw_body,
  # collapse_nested_json, expand_nested_json, prettify_body moved to RecordedTab

  # Handle both param formats (hyphen and underscore) for compatibility
  def handle_event("view_ws_messages", params, socket) do
    session_id = params["session-id"] || params["session_id"]

    # Instead of opening a modal, navigate to the websocket_messages tab with session filter
    Logger.info("[View Messages] Navigating to websocket_messages tab for session: #{session_id}")

    # Switch to websocket_messages tab and send session filter to component
    socket = assign(socket, :active_tab, "websocket_messages")

    # The component will load data when it mounts, but we need to send the session filter
    # after it's mounted via send_update
    send_update(ReactiveProxyWeb.ProxyMonitor.WebSocketMessagesTab,
      id: "websocket-messages-tab",
      session_filter: session_id
    )

    {:noreply, socket}
  end

  # extract_cert_from_exchange moved to RecordedTab
  # Test creation helpers (convert_headers_to_structured_list, handle_create_test, etc.)
  # moved to RecordedTab

  # In-memory filter_by_* functions removed - RecordedTab handles its own filtering
  # via exchange_passes_filters? function
  # Note: Size filter parsing/validation functions removed - RecordedTab owns filter validation

  # Row expansion event forwarding helper
  defp forward_row_event(active_tab, action, row_id) do
    case Map.get(@row_expansion_tabs, active_tab) do
      {module, id} -> send_update(module, [{:id, id}, {action, row_id}])
      nil -> :ok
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

  # SSL skip list helper functions moved to RecordedTab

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

  # Filtering and validation functions removed - each tab component now owns:
  # - RecordedTab: filter validation, row limit, exchange filtering
  # - AppliedRulesTab: rule execution filtering
  # - WebSocketTab: session filtering
  # - WebSocketMessagesTab: message filtering
  # - PassthroughTab: host filtering, passthrough processing

  # Helper to calculate time range in minutes from socket assigns
  # Extracted to reduce cyclomatic complexity in handle_params
  defp get_time_range_minutes(time_range, date_from, date_to, timezone, default \\ 5)

  defp get_time_range_minutes(:custom, date_from, date_to, timezone, default) do
    {from, to} = calculate_date_range(:custom, date_from, date_to, timezone || "UTC")
    if from && to, do: DateTime.diff(to, from, :minute), else: default
  end

  defp get_time_range_minutes(time_range, _date_from, _date_to, _timezone, _default)
       when is_integer(time_range),
       do: time_range

  # Delegate to shared helper modules
  defp load_filters_from_params(params, defaults),
    do: FilterHelpers.load_http_filters_from_params(params, defaults)

  defp build_current_uri(params), do: UrlHelpers.build_current_uri(params)

  defp build_monitor_path_with_tab(socket, tab),
    do: UrlHelpers.build_monitor_path_with_tab(socket.assigns.url_params, tab)

  # Delegate memory formatting to shared helper
  defp format_memory(bytes), do: FormatHelpers.format_bytes(bytes)

  # Body display helper functions (find_record_by_id_and_type_from_db, extract_body_display_params,
  # extract_body_type_from_id, get_record_displayable_content, get_websocket_payload,
  # check_nested_json, detect_nested_json_for_prettify, build_prettify_event_payload,
  # expand_nested_json_content) moved to RecordedTab

  # passes_all_filters removed - RecordedTab handles its own filtering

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
    # Update message count for rate calculation
    message_count = length(batch.messages)
    socket = update(socket, :message_count, &(&1 + message_count))

    # When paused, count pending updates instead of forwarding
    if socket.assigns.paused do
      update(socket, :pending_updates, &(&1 + message_count))
    else
      # Forward batch to RecordedTab if active
      if socket.assigns.active_tab == "recorded" do
        send_update(ReactiveProxyWeb.ProxyMonitor.RecordedTab,
          id: "recorded-tab",
          http_batch: batch
        )
      end

      socket
    end
  end

  defp process_stream_batch_by_type(socket, :websocket_messages, batch) do
    # Forward batch to WebSocketMessagesTab if active
    if socket.assigns.active_tab == "websocket_messages" do
      send_update(ReactiveProxyWeb.ProxyMonitor.WebSocketMessagesTab,
        id: "websocket-messages-tab",
        ws_message_batch: batch
      )
    end

    socket
  end

  defp process_stream_batch_by_type(socket, :certificate_errors, batch) do
    # Forward batch to SSLErrorsTab if active
    if socket.assigns.active_tab == "ssl_errors" do
      send_update(ReactiveProxyWeb.ProxyMonitor.SSLErrorsTab,
        id: "ssl-errors-tab",
        error_batch: batch
      )
    end

    socket
  end

  defp process_stream_batch_by_type(socket, :rule_executions, batch) do
    # Forward batch to AppliedRulesTab if active
    if socket.assigns.active_tab == "applied_rules" do
      send_update(ReactiveProxyWeb.ProxyMonitor.AppliedRulesTab,
        id: "applied-rules-tab",
        rule_batch: batch
      )
    end

    socket
  end

  defp process_stream_batch_by_type(socket, :passthrough_stats, batch) do
    # Forward batch to PassthroughTab if active
    if socket.assigns.active_tab == "passthrough" do
      send_update(ReactiveProxyWeb.ProxyMonitor.PassthroughTab,
        id: "passthrough-tab",
        passthrough_batch: batch
      )

      # Also handle stats updates which need parent time_range context
      Enum.each(batch.messages, fn message ->
        case message do
          {:passthrough_stats_update, stats} ->
            send(self(), {:passthrough_stats_update, stats})

          _ ->
            :ok
        end
      end)
    end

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

  # Helper to normalize tenant_id to string for comparison
  defp normalize_tenant_id(nil), do: nil
  defp normalize_tenant_id(<<_::128>> = binary_uuid), do: Ecto.UUID.cast!(binary_uuid)
  defp normalize_tenant_id(str) when is_binary(str), do: str

  # Handle params helpers - extracted to reduce handle_params complexity

  defp maybe_handle_pause_changed(socket, false, _new_paused), do: socket

  defp maybe_handle_pause_changed(socket, true, new_paused) do
    active_streams = streams_for_tab(socket.assigns.active_tab, socket)

    Enum.each(active_streams, fn stream_type ->
      ReactiveProxy.StreamBuffer.update_pause_state(self(), stream_type, new_paused)
    end)

    socket
    |> assign(:paused, new_paused)
  end

  defp maybe_handle_stats_collapsed_changed(socket, false, _new_stats_collapsed, _url_params),
    do: socket

  defp maybe_handle_stats_collapsed_changed(socket, true, new_stats_collapsed, url_params) do
    current_uri = build_current_uri(url_params)

    socket
    |> assign(:stats_collapsed, new_stats_collapsed)
    |> assign(:url_params, url_params)
    |> assign(:current_uri, current_uri)
    |> assign(:return_to, current_uri)
  end

  defp maybe_handle_filters_collapsed_changed(socket, false, _new_filters_collapsed, _url_params),
    do: socket

  defp maybe_handle_filters_collapsed_changed(socket, true, new_filters_collapsed, url_params) do
    current_uri = build_current_uri(url_params)

    socket
    |> assign(:filters_collapsed, new_filters_collapsed)
    |> assign(:url_params, url_params)
    |> assign(:current_uri, current_uri)
    |> assign(:return_to, current_uri)
  end

  defp apply_time_range_update(socket, false, _opts), do: socket

  defp apply_time_range_update(socket, true, opts) do
    # Note: Tab components handle their own data loading and filter state
    # Parent only updates time range assigns and URL params
    %{
      new_time_range: new_time_range,
      new_date_from: new_date_from,
      new_date_to: new_date_to,
      url_params: url_params
    } = opts

    current_uri = build_current_uri(url_params)

    socket
    |> assign(:time_range, new_time_range)
    |> assign(:date_from, new_date_from)
    |> assign(:date_to, new_date_to)
    |> assign(:url_params, url_params)
    |> assign(:current_uri, current_uri)
    |> assign(:return_to, current_uri)
  end

  defp apply_http_filters_update(socket, false, _filters, _url_params), do: socket

  defp apply_http_filters_update(socket, true, filters, url_params) do
    # Note: Data loading removed - RecordedTab handles its own data loading
    # Parent only syncs URL params; RecordedTab owns filter_form, expanded_rows, etc.
    current_uri = build_current_uri(url_params)

    socket
    |> assign(:filters, filters)
    |> assign(:url_params, url_params)
    |> assign(:current_uri, current_uri)
    |> assign(:return_to, current_uri)
  end

  defp apply_tab_change(socket, false, _new_tab, _url_params), do: socket

  defp apply_tab_change(socket, true, new_tab, url_params) do
    current_uri = build_current_uri(url_params)
    active_streams = streams_for_tab(new_tab, socket)
    ReactiveProxy.StreamBuffer.update_active_streams(self(), active_streams)

    socket
    |> assign(:active_tab, new_tab)
    |> assign(:url_params, url_params)
    |> assign(:current_uri, current_uri)
    |> assign(:return_to, current_uri)
  end

  # Note: apply_error_filters_update removed - SSLErrorsTab now handles its own filters

  defp apply_rules_filters_update(socket, false, _rules_filters), do: socket

  defp apply_rules_filters_update(socket, true, rules_filters) do
    # Just sync parent state for URL params
    # AppliedRulesTab component handles its own filter state, pagination, and data loading
    # Note: Using "rules_" prefix to avoid conflicts with Recorded Traffic params
    url_params =
      socket.assigns.url_params
      |> Map.put("rules_rule_name", rules_filters["rule_name"])
      |> Map.put("rules_host", rules_filters["host"])
      |> Map.put("rules_method", rules_filters["method"])
      |> Map.put("rules_status", rules_filters["status"])
      |> Map.put("rules_path", rules_filters["path"])

    current_uri = build_current_uri(url_params)

    socket
    |> assign(:rules_filters, rules_filters)
    |> assign(:url_params, url_params)
    |> assign(:current_uri, current_uri)
  end

  # Note: apply_passthrough_filters_update simplified
  # PassthroughTab handles its own data loading, parent just syncs URL params
  defp apply_passthrough_filters_update(socket, params) do
    host_filter = Map.get(params, "host", "")
    protocol_filter = Map.get(params, "protocol", "")
    current_url_params = socket.assigns.url_params
    current_host_filter = Map.get(current_url_params, "host", "")
    current_protocol_filter = Map.get(current_url_params, "protocol", "")

    filters_changed =
      host_filter != current_host_filter || protocol_filter != current_protocol_filter

    if filters_changed do
      url_params =
        socket.assigns.url_params
        |> Map.put("host", host_filter)
        |> Map.put("protocol", protocol_filter)

      current_uri = build_current_uri(url_params)

      socket
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
    else
      socket
    end
  end

  # Load rate limit stats for tenant
  defp load_rate_limit_stats(nil) do
    %{http: %{}, websocket: %{}, http_mode: :recording, websocket_mode: :recording}
  end

  defp load_rate_limit_stats(tenant_id) do
    %{
      http: RateLimitChecker.get_current_stats(tenant_id, :http),
      websocket: RateLimitChecker.get_current_stats(tenant_id, :websocket),
      http_mode: RateLimitManager.get_mode(tenant_id, :http),
      websocket_mode: RateLimitManager.get_mode(tenant_id, :websocket)
    }
  end

  # Build URL params with time range handling
  defp build_url_params(
         params,
         active_tab,
         time_range,
         stats_collapsed,
         filters_collapsed,
         paused,
         date_from,
         date_to
       ) do
    time_range_str = if time_range == :custom, do: "custom", else: to_string(time_range)

    params
    |> Map.put("monitor_tab", active_tab)
    |> Map.put("time_range", time_range_str)
    |> Map.put("stats_collapsed", to_string(stats_collapsed))
    |> Map.put("monitor_filters_collapsed", to_string(filters_collapsed))
    |> Map.put("paused", to_string(paused))
    |> maybe_add_date_range(time_range, date_from, date_to)
  end

  defp maybe_add_date_range(params, :custom, date_from, date_to) do
    params
    |> Map.put("date_from", date_from)
    |> Map.put("date_to", date_to)
  end

  defp maybe_add_date_range(params, _time_range, _date_from, _date_to) do
    params
    |> Map.delete("date_from")
    |> Map.delete("date_to")
  end

  # Subscribe to StreamBuffer and PubSub for real-time updates
  defp subscribe_to_streams(socket, nil) do
    Logger.warning("[ProxyMonitor] No tenant_id found - real-time updates disabled")

    assign(socket, :stream_buffer_ref, nil)
  end

  defp subscribe_to_streams(socket, tenant_id) do
    tenant_id_str = normalize_tenant_id(tenant_id)

    tenant_streams = [
      String.to_atom("http_exchanges_tenant_#{tenant_id_str}"),
      String.to_atom("websocket_messages_tenant_#{tenant_id_str}"),
      String.to_atom("certificate_errors_tenant_#{tenant_id_str}"),
      String.to_atom("rule_executions_tenant_#{tenant_id_str}"),
      String.to_atom("passthrough_stats_tenant_#{tenant_id_str}"),
      String.to_atom("rate_limit_stats_tenant_#{tenant_id_str}")
    ]

    # NOTE: We never pass paused: true to StreamBuffer - parent tracks pending_updates internally
    ReactiveProxy.StreamBuffer.subscribe(
      tenant_streams,
      self(),
      active_tab: socket.assigns.active_tab
    )

    stream_buffer_ref = Process.monitor(ReactiveProxy.StreamBuffer)

    Phoenix.PubSub.subscribe(
      ReactiveProxy.PubSub,
      "proxy:#{tenant_id_str}:websocket_sessions"
    )

    Logger.info("[ProxyMonitor] Subscribed to StreamBuffer for tenant #{tenant_id_str}")

    assign(socket, :stream_buffer_ref, stream_buffer_ref)
  end

  # Detect reconnect and emit telemetry
  defp detect_reconnect(socket) do
    if socket.assigns[:mount_count] && socket.assigns.mount_count > 0 do
      Logger.warning("[ProxyMonitor] WebSocket RECONNECTED - PID: #{inspect(self())}")

      :telemetry.execute(
        @telemetry_prefix ++ [:reconnect],
        %{count: 1},
        %{pid: self(), mount_count: socket.assigns.mount_count + 1}
      )

      true
    else
      Logger.info("[ProxyMonitor] LiveView connected (first mount)")
      false
    end
  end
end
