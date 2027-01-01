defmodule AlterneraWeb.ProxyMonitorLive do
  @moduledoc """
  LiveView for monitoring proxy requests and responses in real-time.
  Displays streaming requests/responses with visual linking.
  """

  use AlterneraWeb, :live_view
  use AlterneraWeb.PaletteAction

  import AlterneraWeb.Components.QuickFilters, only: [counted_rows: 1, quick_filters: 1]
  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]
  require Logger

  alias Alternera.Proxy.PassthroughStatsCollector
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.RateLimiting.RateLimitChecker
  alias Alternera.RateLimiting.RateLimitManager
  alias Alternera.Settings
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers

  # Shared helper modules
  alias AlterneraWeb.Live.Hooks.VisibilityHook
  alias AlterneraWeb.Live.Shared.FrozenWindow
  alias AlterneraWeb.Live.Shared.MaskingReveal
  alias AlterneraWeb.Live.Shared.ViewerModalParam
  alias AlterneraWeb.Periods
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.Offline
  alias AlterneraWeb.ProxyMonitor.Shared.RangeLimit
  alias AlterneraWeb.ProxyMonitor.Shared.RateLimitHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.RecordingShed
  alias AlterneraWeb.ProxyMonitor.Shared.SubscriptionHelpers
  alias AlterneraWeb.ProxyMonitor.UrlHelpers
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents
  alias AlterneraWeb.TestWriteAccess

  import AlterneraWeb.NotificationHelpers

  @works_offline true

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  # Telemetry event prefixes
  @telemetry_prefix [:alternera, :live_view, :proxy_monitor]
  @health_check_interval 5_000

  # Collapsible field groups in expanded HTTP exchange details (details_collapsed URL param)
  @details_groups AlterneraWeb.Components.HttpExchangeDetailsGroups.all()

  # The HTTP tab's viewer modals' URL parameters (spec 066), as
  # `AlterneraWeb.ViewerModals.params_for_route(ProxyMonitorLive, :index)`
  # lists them (pinned in `ViewerModalsTest`). Written out rather than read
  # from it: the guard below needs them at compile time, and ViewerModals
  # names the LiveViews, which reach the proxy core, so reading it here
  # recompiled this page on every core edit.
  @viewer_params ~w(trace pipeline_executions)

  @doc """
  What the assistant sidebar is told is selected here (spec 057, FR-014):
  the monitor tab and the expanded exchange. Read by
  `AlterneraWeb.Live.Hooks.AssistantHook.page_context/1` at send time.
  """
  def assistant_page_context(assigns) do
    [page: :monitor, tab: assigns[:active_tab], exchange_id: assigns[:selected_exchange_id]]
  end

  @impl true
  def mount(params, _session, socket) do
    # Emit telemetry event for mount
    :telemetry.execute(
      @telemetry_prefix ++ [:mount],
      %{count: 1},
      %{connected: connected?(socket), pid: self()}
    )

    current_user = socket.assigns.current_user
    user_prefs = load_user_preferences(current_user)
    tenant_settings = load_tenant_settings(current_user)
    range_limit = RangeLimit.for_tenant(socket.assigns[:current_tenant])
    {limited_params, range_notice} = limit_range(params, range_limit, user_prefs.timezone)
    mount_params = parse_mount_params(limited_params)

    socket =
      socket
      |> assign(range_limit: range_limit, range_notice: range_notice)
      |> assign(:database_away, Offline.away?())
      |> assign_base_settings(current_user, user_prefs, tenant_settings)
      |> assign_url_state(mount_params)
      |> assign_stream_state()
      |> assign(:selected_exchange_id, nil)
      |> VisibilityHook.attach(
        on_hidden: &on_tab_hidden/1,
        on_visible: &on_tab_visible/1,
        restart_timer: {:monitor_health, @health_check_interval}
      )
      |> maybe_subscribe_on_connect(tenant_settings.tenant_id)

    {:ok, socket}
  end

  @doc """
  The database went away or is back, for a page that was open
  (`AlterneraWeb.OfflineGuard`): the tab on screen reads what it left out. That
  may also be after a check or two that were missed, which nobody was told of.
  """
  def database_health_changed(socket) do
    away? = Offline.away?()

    if not away?,
      do: refresh_active_tab(socket.assigns.active_tab, socket.assigns.paused_at)

    assign(socket, :database_away, away?)
  end

  @impl true
  # The Applied Rules tab moved to the Pipelines page (Executions tab) -
  # redirect old deep links there, carrying over the rules_* filter params
  def handle_params(%{"monitor_tab" => "applied_pipelines"} = params, _uri, socket) do
    exec_params =
      params
      |> Map.take(
        ~w(pipelines_pipeline_name pipelines_host pipelines_exchange_id pipelines_status pipelines_path
           time_range tenant_id)
      )
      |> Map.merge(%{
        "pipelines_tab" => "executions",
        "pipelines_date_from" => params["date_from"],
        "pipelines_date_to" => params["date_to"]
      })
      |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
      |> Map.new()

    {:noreply, push_navigate(socket, to: "/pipelines?" <> URI.encode_query(exec_params))}
  end

  def handle_params(params, _uri, socket) do
    # Check for tenant change from URL param (per-tab tenant support)
    socket = maybe_handle_tenant_change(socket, params)

    # A range wider than Live shows is shortened before anything reads it. A
    # URL without one keeps the range on show, which can be too wide for the
    # tenant just switched to.
    {params, range_notice} =
      params
      |> keep_time_range(socket.assigns[:time_range])
      |> limit_range(socket.assigns.range_limit, socket.assigns.timezone)

    # Handle URL parameter changes from push_patch
    filters = load_filters_from_params(params, FilterHelpers.default_http_filters())

    # Check for tab parameter change
    new_tab = Map.get(params, "monitor_tab", "http")
    tab_changed = new_tab != socket.assigns.active_tab

    # Check for time_range parameter change
    # Preserve current time_range when not in URL params (e.g. tenant switch)
    default_time_range = socket.assigns[:time_range] || 60

    new_time_range =
      DatetimeHelpers.parse_time_range(Map.get(params, "time_range"), default_time_range)

    time_range_changed = new_time_range != socket.assigns.time_range

    new_time_anchor =
      Periods.parse_anchor(new_time_range, Map.get(params, "time_at"), socket.assigns.timezone)

    time_anchor_changed = new_time_anchor != socket.assigns.time_anchor

    # Check for custom date range parameter changes
    new_date_from = Map.get(params, "date_from", "")
    new_date_to = Map.get(params, "date_to", "")

    date_range_changed =
      new_date_from != socket.assigns.date_from or new_date_to != socket.assigns.date_to

    # Check for pause parameter change. The anchor's presence is the pause, and
    # its value is the instant every list freezes its query window at.
    new_paused_at = FrozenWindow.parse(params)
    pause_changed = new_paused_at != socket.assigns.paused_at

    # Check for collapsed stats parameter change
    new_stats_collapsed = parse_bool_param(Map.get(params, "stats_collapsed"))
    stats_collapsed_changed = new_stats_collapsed != socket.assigns.stats_collapsed

    # Check for collapsed filters parameter change
    new_filters_collapsed = params["monitor_filters_collapsed"] != "false"
    filters_collapsed_changed = new_filters_collapsed != socket.assigns.filters_collapsed

    # Collapsed detail groups in expanded rows (e.g. "client,transport")
    new_details_collapsed = parse_details_collapsed(Map.get(params, "details_collapsed"))

    # Check if filters actually changed to avoid infinite loops
    filters_changed = filters != socket.assigns.filters

    # Check for metric_timeline_graph parameter change
    new_metric_timeline_graph = Map.get(params, "metric_timeline_graph", "response_time")
    new_metric_timeline_node = Map.get(params, "metric_timeline_node", "")

    # Update URL params with current params
    time_range_str = if new_time_range == :custom, do: "custom", else: to_string(new_time_range)

    url_params =
      params
      |> Map.put("monitor_tab", new_tab)
      # The viewer modals are the HTTP tab's (spec 066).
      |> then(fn p -> if new_tab == "http", do: p, else: Map.drop(p, @viewer_params) end)
      |> Map.put("time_range", time_range_str)
      |> put_time_anchor(new_time_anchor)
      |> FrozenWindow.put_param(new_paused_at)
      |> Map.put("stats_collapsed", to_string(new_stats_collapsed))
      |> Map.put("monitor_filters_collapsed", to_string(new_filters_collapsed))
      |> then(fn p ->
        if new_details_collapsed == [] do
          Map.delete(p, "details_collapsed")
        else
          Map.put(p, "details_collapsed", Enum.join(new_details_collapsed, ","))
        end
      end)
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

    # Always assign url_params and current_uri early so later apply_* functions have access to the latest params
    # and the sidebar links are always up-to-date with the current URL params including tenant_id
    current_uri = build_current_uri(url_params)

    range_changed? = time_range_changed or time_anchor_changed or date_range_changed

    socket =
      socket
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> assign(:details_collapsed_groups, new_details_collapsed)
      |> put_range_notice(range_notice, range_changed?)

    socket =
      apply_http_filters_update(socket, filters_changed, filters, url_params)

    socket =
      apply_tab_change(socket, tab_changed, new_tab, url_params)

    time_range_opts = %{
      new_time_range: new_time_range,
      new_time_anchor: new_time_anchor,
      new_date_from: new_date_from,
      new_date_to: new_date_to,
      url_params: url_params
    }

    socket =
      apply_time_range_update(
        socket,
        range_changed?,
        time_range_opts
      )

    socket =
      maybe_handle_pause_changed(socket, pause_changed, new_paused_at)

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

    # Sync WS session filters from URL params (restores filters on page reload / navigate-back)
    socket = apply_ws_session_filters_update(socket, params)

    # Sync WS message filters from URL params (restores filters on page reload / navigate-back)
    socket = apply_ws_message_filters_update(socket, params)

    # Always keep metric_timeline_graph in sync with URL params
    socket = assign(socket, :metric_timeline_graph, new_metric_timeline_graph)
    socket = assign(socket, :metric_timeline_node, new_metric_timeline_node)

    {:noreply, socket}
  end

  @impl true
  # Clean up StreamBuffer subscription on disconnect (T032)
  def terminate(_reason, socket) do
    if connected?(socket) do
      Alternera.StreamBuffer.unsubscribe(self())
    end

    :ok
  end

  @impl true
  # HttpTab holds a request's pending row back briefly (see its
  # @pending_defer_ms) so an exchange that completes quickly costs one stream
  # insert instead of two. A LiveComponent's timers land here, in the parent
  # process, so route it back. If the user has since left the tab the component
  # is gone along with everything it was holding, and there is nothing to flush.
  def handle_info(:flush_deferred_pending, socket) do
    if socket.assigns.active_tab == "http" do
      send_update(AlterneraWeb.ProxyMonitor.HttpTab,
        id: "http-tab",
        flush_deferred_pending: true
      )
    end

    {:noreply, socket}
  end

  # Handle batched messages from StreamBuffer
  # A tab read the viewer's permission as it loaded rows, or as the viewer
  # peeked at a value, and found it changed (MaskingReveal). The page's
  # assigns follow; the tab has already corrected its own.
  def handle_info({:masking_permission_changed, _permitted?}, socket) do
    {_changed, socket} = MaskingReveal.refresh(socket, "ProxyMonitor")
    {:noreply, socket}
  end

  def handle_info({:stream_batch, stream_type, batch}, socket) do
    # Track dropped messages - but only log/notify when tab is visible and not paused
    # When paused or hidden, dropping messages is expected behavior
    paused = Map.get(socket.assigns, :paused, false)
    tab_hidden = Map.get(socket.assigns, :tab_hidden, false)
    ignore_streams = Map.get(socket.assigns, :ignore_dropped_for_streams, MapSet.new())
    ignore_this_stream = MapSet.member?(ignore_streams, stream_type)

    socket =
      if batch.dropped > 0 and !paused and !tab_hidden and !ignore_this_stream do
        Logger.warning(
          "[ProxyMonitor] StreamBuffer dropped #{batch.dropped} messages for #{stream_type}"
        )

        # Get drop notification state for this stream type from consolidated map
        drop_state = socket.assigns.drop_notification_state
        stream_state = Map.get(drop_state, stream_type, %{dropped: 0, last_notified: 0})
        last_notified = stream_state.last_notified
        now = System.system_time(:second)

        # Update UI counter immediately
        socket = update(socket, :dropped_messages, &(&1 + batch.dropped))

        # Accumulate dropped count for notification
        new_dropped_total = stream_state.dropped + batch.dropped

        # Show notification at most every 600 seconds (10 minutes)
        if now - last_notified >= 600 do
          new_stream_state = %{dropped: 0, last_notified: now}
          new_drop_state = Map.put(drop_state, stream_type, new_stream_state)

          socket
          |> assign(:drop_notification_state, new_drop_state)
          |> notify_error(
            "StreamBuffer dropped #{new_dropped_total} #{stream_type} messages in last minute (high load)"
          )
        else
          # Just accumulate, don't notify yet
          new_stream_state = %{stream_state | dropped: new_dropped_total}
          new_drop_state = Map.put(drop_state, stream_type, new_stream_state)
          assign(socket, :drop_notification_state, new_drop_state)
        end
      else
        socket
        # Clear the per-stream ignore flag after first batch (drops were from while hidden/inactive)
        |> then(fn s ->
          if ignore_this_stream do
            new_ignore_set = MapSet.delete(ignore_streams, stream_type)
            assign(s, :ignore_dropped_for_streams, new_ignore_set)
          else
            s
          end
        end)
        # Reset dropped counter when system is healthy (no drops in this batch)
        |> then(fn s -> if batch.dropped == 0, do: assign(s, :dropped_messages, 0), else: s end)
      end

    # Process batch by routing to appropriate processor. A paused view drops the
    # batch here, once, rather than relying on every per-stream clause and every
    # child component to remember to check.
    socket =
      if paused do
        socket
      else
        process_stream_batch(socket, stream_type, batch)
      end

    {:noreply, socket}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, socket)
      when reason in [:shutdown, :normal] and ref == socket.assigns.stream_buffer_ref do
    # StreamBuffer exited cleanly (app shutting down) — do not attempt to resubscribe
    Logger.info("[ProxyMonitor] StreamBuffer stopped (#{inspect(reason)}), not resubscribing")
    {:noreply, socket}
  end

  def handle_info({:DOWN, ref, :process, _pid, {:shutdown, reason}}, socket)
      when ref == socket.assigns.stream_buffer_ref do
    # StreamBuffer exited with {:shutdown, reason} tuple — clean shutdown, don't resubscribe
    Logger.info(
      "[ProxyMonitor] StreamBuffer stopped ({:shutdown, #{inspect(reason)}}), not resubscribing"
    )

    {:noreply, socket}
  end

  # Crash handler — guarded by ref to avoid catching :DOWN from unrelated monitors.
  def handle_info({:DOWN, ref, :process, _pid, reason}, socket)
      when ref == socket.assigns.stream_buffer_ref do
    Logger.error("[ProxyMonitor] StreamBuffer crashed: #{inspect(reason)} - resubscribing...")

    # Get current tenant_id
    tenant_id = socket.assigns.current_tenant.id

    # Use cached tenant streams from SubscriptionHelpers to avoid repeated String.to_atom calls
    tenant_streams = SubscriptionHelpers.all_tenant_streams(tenant_id)

    # Resubscribe to streams
    # NOTE: We never pass paused: true to StreamBuffer - parent tracks pending_updates internally
    Alternera.StreamBuffer.subscribe(
      tenant_streams,
      self(),
      active_tab: socket.assigns.active_tab
    )

    # Set up new monitor
    stream_buffer_ref = Process.monitor(Alternera.StreamBuffer)

    # Notify user and ignore drops from first batch after reconnect
    socket =
      socket
      |> assign(:stream_buffer_ref, stream_buffer_ref)
      |> assign(:ignore_dropped_for_streams, MapSet.new(tenant_streams))
      |> notify_info("Streaming reconnected after temporary interruption")

    {:noreply, socket}
  end

  # What a node sheds for this tenant while the recording database is away
  # (`RecordingOutage.announce_shed/1`). One still in the mailbox from before
  # a tenant switch is another tenant's, and is dropped.
  def handle_info({:recording_shed, tenant_id, node, counts}, socket) do
    if tenant_id == socket.assigns.current_tenant_id do
      shed = RecordingShed.put(socket.assigns.recording_shed, node, counts)
      {:noreply, put_recording_shed(socket, shed)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:passthrough_stats_update, %{current: _stats, timestamp: _timestamp}}, socket) do
    # Forward to PassthroughTab if we're on that tab (component owns its own stats).
    # Not to an earlier window the range's ‹ › stepped back to: these totals
    # end now, and would overwrite the ones the tab read for that window.
    if socket.assigns.active_tab == "passthrough" and
         not is_nil(socket.assigns.current_tenant_id) and
         is_nil(socket.assigns.time_anchor) and not Offline.away?() do
      # Calculate time_range_minutes from custom dates if applicable
      time_range_minutes =
        DatetimeHelpers.get_time_range_minutes(
          socket.assigns.time_range,
          socket.assigns[:date_from],
          socket.assigns[:date_to],
          socket.assigns[:timezone]
        )

      # Fetch stats for the selected time range
      stats =
        PassthroughStatsCollector.get_stats_for_time_range(
          socket.assigns.current_tenant_id,
          time_range_minutes,
          until: socket.assigns.paused_at
        )

      send_update(AlterneraWeb.ProxyMonitor.PassthroughTab,
        id: "passthrough-tab",
        passthrough_stats_update: stats
      )
    end

    {:noreply, socket}
  end

  # Consolidated simple URL params handlers - just merge and push_patch
  def handle_info({tab, {:url_params_changed, params}}, socket)
      when tab in [
             :passthrough_tab,
             :metrics_tab
           ] do
    url_params = Map.merge(socket.assigns.url_params, params)
    {:noreply, push_patch(socket, to: build_current_uri(url_params))}
  end

  # Connections tab URL params handler - cleans connection-specific params on cross-tab navigation
  # Also clears the target tab's filter keys (except time_range) so "Show Traffic"
  # navigates to a clean view filtered only by connection ID
  def handle_info({:connections_tab, {:url_params_changed, params}}, socket) do
    keys_to_clear = filter_keys_for_target_tab(params["monitor_tab"])

    # Only clear connection-specific params when navigating to a different monitor tab
    url_params =
      if params["monitor_tab"] do
        socket.assigns.url_params
        |> Map.delete("connection_id")
        |> Map.delete("connection_subtab")
        |> Map.drop(keys_to_clear)
        |> Map.merge(params)
      else
        socket.assigns.url_params
        |> Map.merge(params)
      end

    {:noreply, push_patch(socket, to: build_current_uri(url_params))}
  end

  # Consolidated pause handler - all tabs use global pause state
  @pause_events [
    :http_pause_changed,
    :ssl_errors_pause_changed,
    :passthrough_pause_changed,
    :websocket_pause_changed,
    :websocket_messages_pause_changed,
    :connections_pause_changed
  ]

  def handle_info({event, paused}, socket) when event in @pause_events do
    # Tabs report the intent as a boolean; the parent owns the anchor it freezes at.
    paused_at = if paused, do: FrozenWindow.anchor_now(), else: nil
    url_params = FrozenWindow.put_param(socket.assigns.url_params, paused_at)
    path = build_current_uri(url_params)

    socket =
      socket
      |> apply_stream_pause(paused)
      |> maybe_refresh_for_anchor(socket.assigns.paused_at, paused_at)
      |> assign_pause(paused_at)
      |> assign(:auto_paused, false)
      |> assign(:pending_updates, if(paused, do: socket.assigns.pending_updates, else: 0))
      |> assign(:url_params, url_params)
      |> push_patch(to: path)

    {:noreply, socket}
  end

  # What the sidebar's quick filters say, from the HTTP tab. Under load the
  # requests in progress change with every batch, so the page takes the
  # newest once a second.
  def handle_info({:http_tab, {:quick_counts, counts}}, socket) do
    if socket.assigns.quick_counts_held? do
      {:noreply, assign(socket, :next_quick_counts, counts)}
    else
      Process.send_after(self(), :show_quick_counts, 1_000)
      {:noreply, assign(socket, quick_counts: counts, quick_counts_held?: true)}
    end
  end

  def handle_info(:show_quick_counts, %{assigns: %{next_quick_counts: nil}} = socket),
    do: {:noreply, assign(socket, :quick_counts_held?, false)}

  def handle_info(:show_quick_counts, socket) do
    Process.send_after(self(), :show_quick_counts, 1_000)

    {:noreply,
     assign(socket, quick_counts: socket.assigns.next_quick_counts, next_quick_counts: nil)}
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

  # Complex URL params handlers - filter specific keys before merging.
  # `http_page`, `errors_page`, `ws_page` and `ws_messages_page` are listed with
  # the filters so that a new filter always starts over from page 1, including
  # where the tab has not loaded yet to republish its page: "Show Traffic" on a
  # connection opens the tab under a new filter through
  # `filter_keys_for_target_tab/1`, "View Messages" on a session drops the
  # messages tab's keys the same way, and a page left in the URL would
  # otherwise carry over. The tabs publish the page itself through the plain-merge
  # `{:row_expansion, ...}` handler below.
  #
  # Every tab shares one query string, so a key two tabs read is a filter that
  # follows the user from one tab to the other. The WebSocket and Connections
  # tabs write the keys the HTTP and Passthrough tabs also use under a prefix
  # of their own (`ws_url`, `msg_direction`, `conn_status`, ...), as the SSL
  # errors tab does with `error_host`. `inbound_connection_id` stays shared on
  # purpose: it names the same connection on both tabs that read it.
  @tab_filter_keys %{
    websocket_tab:
      ~w(ws_url ws_status upstream_host inbound_connection_id time_range date_from date_to ws_page),
    websocket_messages_tab:
      ~w(session_id msg_url msg_direction message_type payload size_min size_max ws_messages_page),
    http_tab:
      ~w(id methods status protocol client_protocol direction termination upstream on_error environment url query_params headers body response_time_min response_time_max request_body_size response_body_size connection_id parent_exchange_id trace_id correlation_id simulation time_range date_from date_to http_page),
    ssl_errors_tab:
      ~w(error_host error_message error_direction inbound_connection_id time_range date_from date_to errors_page)
  }

  # Keys that should only be stripped from URL when the incoming params explicitly replace them.
  # This prevents time_range from resetting to the default when a filter change doesn't include it.
  @preserved_url_keys ~w(time_range date_from date_to)

  # Which connection the Connections tab has selected. The same keys double as
  # filters on other tabs — that is deliberate for "Show Traffic", which
  # navigates and filters in one step — so they must not survive a plain tab
  # click. Otherwise opening a connection from an HTTP exchange and then
  # returning to the HTTP tab silently filters the list down to that
  # connection: the rows vanish, and with them the expanded-row state, which is
  # pruned to the rows on screen and cannot be recovered.
  @connection_selection_keys ~w(connection_id connection_subtab)

  # Expanded-row state from any tab. A plain merge on purpose: the
  # {:url_params_changed, ...} clauses strip the sending tab's filter keys
  # unless the message repeats them, which would wipe the tab's filters out of
  # the URL every time a row was expanded.
  def handle_info({:row_expansion, {:expansion_changed, params}}, socket) do
    url_params = Map.merge(socket.assigns.url_params, params)
    current_uri = build_current_uri(url_params)

    # Tabs re-publish their expanded set after every load, so most of these
    # messages carry no change — patching anyway would spam the browser with
    # identical URLs on every refresh tick.
    if current_uri == socket.assigns.current_uri do
      {:noreply, assign(socket, :url_params, url_params)}
    else
      {:noreply,
       socket
       |> assign(:url_params, url_params)
       |> assign(:current_uri, current_uri)
       |> push_patch(to: current_uri, replace: true)}
    end
  end

  def handle_info({tab, {:url_params_changed, params}}, socket)
      when is_map_key(@tab_filter_keys, tab) do
    filter_keys = Map.fetch!(@tab_filter_keys, tab)

    url_params =
      socket.assigns.url_params
      |> Enum.reject(fn {key, _value} ->
        key in filter_keys and (key not in @preserved_url_keys or Map.has_key?(params, key))
      end)
      |> Enum.into(%{})
      |> Map.merge(params)

    current_uri = build_current_uri(url_params)

    # A filter change replaces the current history entry — typing in a filter
    # should not bury the back button under one entry per keystroke. Leaving
    # for another tab is navigation and has to PUSH, or the entry it replaces
    # is the state the user was actually in: opening a connection from an
    # expanded exchange replaced the entry holding their collapsed groups and
    # expanded rows, so the back button skipped straight past it to whatever
    # came before.
    replace? = not navigates_to_other_tab?(params, socket)

    socket =
      socket
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> push_patch(to: current_uri, replace: replace?)

    {:noreply, socket}
  end

  def handle_info({:websocket_tab, {:view_ws_messages, params}}, socket) do
    {:noreply, elem(handle_event("view_ws_messages", params, socket), 1)}
  end

  # The HTTP tab's viewer modals (spec 066, `ViewerModalParam`): `trace` and
  # `pipeline_executions`, each the exchange the modal shows. Opening adds a
  # history entry, so Back closes the modal and a reload opens it again;
  # closing one the URL opened, or a value HttpTab refused, replaces the
  # entry. Closing one opened by a click never comes here: HttpTab goes back
  # in the browser's history instead, and the patch that follows reaches
  # handle_params.
  def handle_info({:viewer_modal, param, outcome}, socket) when param in @viewer_params,
    do: {:noreply, patch_viewer_param(socket, param, outcome)}

  def handle_info({:http_tab, {:clear_filters_storage, _}}, socket) do
    {:noreply, push_event(socket, "clear_filters_storage", %{})}
  end

  # Deferred data refresh from tabs (so loading spinner renders before the blocking query)
  def handle_info({:http_tab, {:refresh_data}}, socket) do
    send_update(AlterneraWeb.ProxyMonitor.HttpTab, id: "http-tab", refresh: true)
    {:noreply, socket}
  end

  # Tracks which exchange is expanded so the server-rendered "Copy URL" palette button
  # (to be added in a follow-up) can render the correct phx-value-exchange-id.
  def handle_info({:palette_exchange_selected, exchange_id}, socket) do
    {:noreply, assign(socket, :selected_exchange_id, exchange_id)}
  end

  def handle_info(:palette_exchange_deselected, socket) do
    {:noreply, assign(socket, :selected_exchange_id, nil)}
  end

  # Auto-pause when expanding rows, auto-resume when all collapsed (user setting)
  def handle_info({tab, {:auto_pause_on_expand, should_pause}}, socket)
      when tab in [:http_tab, :websocket_messages_tab] do
    current_paused = socket.assigns.paused

    if should_pause != current_paused do
      paused_at = if should_pause, do: FrozenWindow.anchor_now(), else: nil
      url_params = FrozenWindow.put_param(socket.assigns.url_params, paused_at)
      path = build_current_uri(url_params)

      socket =
        socket
        |> apply_stream_pause(should_pause)
        |> maybe_refresh_for_anchor(socket.assigns.paused_at, paused_at)
        |> assign_pause(paused_at)
        |> assign(:auto_paused, should_pause)
        |> assign(:pending_updates, if(should_pause, do: socket.assigns.pending_updates, else: 0))
        |> assign(:url_params, url_params)
        |> push_patch(to: path)

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  # NOTE: http_pause_changed is handled by the consolidated @pause_events handler above

  # Consolidated debounced filter forwarding handlers
  @debounced_filter_ids %{
    apply_http_filters: "http-tab",
    apply_ws_session_filters: "websocket-tab",
    apply_ws_message_filters: "websocket-messages-tab"
  }

  def handle_info({event, module, filters, ref}, socket)
      when is_map_key(@debounced_filter_ids, event) do
    id = Map.fetch!(@debounced_filter_ids, event)
    send_update(module, id: id, apply_filters: filters, filter_ref: ref)
    {:noreply, socket}
  end

  # Note: ignore_host, download_body, create_mock_from_exchange, create_spy_from_exchange,
  # show_response_modal handlers removed - HttpTab handles these directly

  def handle_info(:monitor_health, socket) do
    schedule_next_health_check(socket)

    {:message_queue_len, queue_len} = Process.info(self(), :message_queue_len)
    {:memory, memory} = Process.info(self(), :memory)

    {rate, now} = calculate_message_rate(socket)

    emit_health_telemetry(socket, queue_len, memory, rate)
    warn_if_queue_overflow(queue_len)

    rate_limit_stats = gather_rate_limit_stats(socket)
    memory_formatted = format_memory(memory)
    pending_updates = count_pending_updates(socket)

    # Process health keeps ticking while paused.
    socket = assign(socket, :pending_updates, pending_updates)

    maybe_notify_http_tab(socket, %{
      queue_len: queue_len,
      memory_formatted: memory_formatted,
      rate_limit_stats: rate_limit_stats
    })

    send_stats_tick(socket.assigns.active_tab)

    {:noreply,
     socket
     |> assign(:message_queue_len, queue_len)
     |> assign(:memory_usage, navbar_memory(memory_formatted))
     |> assign(:rate_limit_stats, rate_limit_stats)
     |> assign(:message_count, 0)
     |> assign(:last_health_check_time, now)}
  end

  defp patch_viewer_param(socket, param, outcome) do
    url_params = ViewerModalParam.next_params(socket.assigns.url_params, param, outcome)
    current_uri = build_current_uri(url_params)

    if current_uri == socket.assigns.current_uri do
      assign(socket, :url_params, url_params)
    else
      socket
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> push_patch(to: current_uri, replace: ViewerModalParam.replace?(outcome))
    end
  end

  @doc false
  # For `AlterneraWeb.ViewerModalsTest`: a viewer modal's parameter must
  # not be one of the monitor's filter keys.
  def tab_filter_keys, do: @tab_filter_keys

  # Rows recorded since the freeze — the "N pending" badge. Counted from the
  # anchor rather than accumulated from broadcasts, which never arrive while
  # paused, and which a reload or a tab switch would reset anyway.
  defp count_pending_updates(%{assigns: %{paused_at: nil}}), do: 0

  defp count_pending_updates(socket) do
    case pending_resource(socket) do
      nil ->
        0

      resource ->
        FrozenWindow.count_new(resource,
          paused_at: socket.assigns.paused_at,
          tenant_id: socket.assigns[:current_tenant_id],
          actor: socket.assigns[:current_user]
        )
    end
  end

  # The list each tab is showing. Passthrough and metrics aggregate rather than
  # list rows, so they have nothing to count.
  defp pending_resource(socket) do
    case socket.assigns.active_tab do
      "http" -> Alternera.Proxy.HttpExchange
      "websocket" -> Alternera.Proxy.WebSocketSession
      "websocket_messages" -> Alternera.Proxy.WebSocketMessage
      "ssl_errors" -> Alternera.Proxy.CertificateError
      "connections" -> pending_connection_resource(socket)
      _ -> nil
    end
  end

  defp pending_connection_resource(socket) do
    case Map.get(socket.assigns.url_params, "connection_subtab") do
      "outbound" -> Alternera.Proxy.OutboundConnection
      _ -> Alternera.Proxy.InboundConnection
    end
  end

  @time_range_keys ~w(time_range date_from date_to)

  # Returns filter keys (excluding time_range) for a target tab name.
  # Used by "Show Traffic" navigation to clear stale filters before switching tabs.
  defp navigates_to_other_tab?(params, socket) do
    case Map.get(params, "monitor_tab") do
      nil -> false
      tab -> tab != socket.assigns.active_tab
    end
  end

  defp filter_keys_for_target_tab(tab_name) do
    tab_atom =
      case tab_name do
        "http" -> :http_tab
        "websocket" -> :websocket_tab
        "ssl_errors" -> :ssl_errors_tab
        _ -> nil
      end

    if tab_atom do
      @tab_filter_keys |> Map.get(tab_atom, []) |> Enum.reject(&(&1 in @time_range_keys))
    else
      []
    end
  end

  defp schedule_next_health_check(socket) do
    unless socket.assigns.tab_hidden do
      Process.send_after(self(), :monitor_health, @health_check_interval)
    end
  end

  defp calculate_message_rate(socket) do
    now = System.system_time(:millisecond)
    time_since_last_check = now - socket.assigns.last_health_check_time

    rate =
      if time_since_last_check > 0 do
        socket.assigns.message_count * 1000.0 / time_since_last_check
      else
        0.0
      end

    {rate, now}
  end

  defp emit_health_telemetry(socket, queue_len, memory, rate) do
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
  end

  defp warn_if_queue_overflow(queue_len) when queue_len > 1000 do
    Logger.warning("[ProxyMonitor] Message queue overflow: #{queue_len} messages pending")

    :telemetry.execute(
      @telemetry_prefix ++ [:queue_overflow],
      %{queue_length: queue_len},
      %{pid: self()}
    )
  end

  defp warn_if_queue_overflow(_queue_len), do: :ok

  defp gather_rate_limit_stats(socket) do
    tenant_id = socket.assigns.current_user && socket.assigns.current_user.current_tenant_id

    if tenant_id do
      %{
        http: RateLimitChecker.get_current_stats(tenant_id, :http),
        websocket: RateLimitChecker.get_current_stats(tenant_id, :websocket),
        http_mode: RateLimitManager.get_mode(tenant_id, :http),
        websocket_mode: RateLimitManager.get_mode(tenant_id, :websocket)
      }
    else
      socket.assigns.rate_limit_stats
    end
  end

  defp maybe_notify_http_tab(%{assigns: %{active_tab: "http"}} = socket, stats) do
    send_update(AlterneraWeb.ProxyMonitor.HttpTab,
      id: "http-tab",
      stats_update: %{
        message_queue_len: stats.queue_len,
        dropped_messages: socket.assigns.dropped_messages,
        pending_updates: socket.assigns.pending_updates,
        rate_limit_stats: stats.rate_limit_stats,
        # Said again on this tick so that a node gone silent drops out.
        recording_shed: RecordingShed.summary(socket.assigns.recording_shed)
      }
    )
  end

  defp maybe_notify_http_tab(_socket, _stats), do: :ok

  defp put_recording_shed(socket, shed) do
    if socket.assigns.active_tab == "http" do
      send_update(AlterneraWeb.ProxyMonitor.HttpTab,
        id: "http-tab",
        stats_update: %{recording_shed: RecordingShed.summary(shed)}
      )
    end

    assign(socket, :recording_shed, shed)
  end

  # WebSocket session helpers
  defp should_handle_ws_session?(socket, session) do
    session_tenant_id = SubscriptionHelpers.normalize_tenant_id(session.tenant_id)
    current_tenant_id = SubscriptionHelpers.normalize_tenant_id(socket.assigns.current_tenant_id)

    socket.assigns.active_tab == "websocket" and
      not is_nil(current_tenant_id) and
      session_tenant_id == current_tenant_id
  end

  # Stream/buffer management functions removed - tabs handle their own streams and filtering
  # (ws session/message streaming, cert error streaming, buffered message processing,
  # flush_proxy_messages, memory reset)

  # Clicking the tab that is already open changes nothing, unless it clears a
  # connection selection below. Patching anyway pushed a duplicate history
  # entry, so Back had to be pressed twice, and re-rendered the sidebar for it.
  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    if tab == socket.assigns.active_tab and
         not Enum.any?(@connection_selection_keys, &Map.has_key?(socket.assigns.url_params, &1)) do
      {:noreply, socket}
    else
      Logger.info("[Tab Switch] Switching to tab: #{tab}")

      # Update URL with tab parameter - this will trigger handle_params which will:
      # 1. Update the active_tab assign
      # 2. Load data for the tab via load_tab_data
      socket = update(socket, :url_params, &Map.drop(&1, @connection_selection_keys))

      {:noreply, push_patch(socket, to: build_monitor_path_with_tab(socket, tab))}
    end
  end

  # A quick filter of the HTTP list is its Status filter, so the tab applies
  # it as it does one typed, and writes the address.
  @quick_statuses %{
    "all" => "",
    "client_errors" => "4xx",
    "server_errors" => "5xx",
    "in_progress" => "pending"
  }

  def handle_event("show_only", %{"kind" => kind}, socket)
      when is_map_key(@quick_statuses, kind) do
    send_update(AlterneraWeb.ProxyMonitor.HttpTab,
      id: "http-tab",
      show_status: @quick_statuses[kind]
    )

    {:noreply, socket}
  end

  @palette_events ~w[switch_tab switch_connections_subtab toggle_pause toggle_stats_panel
                     toggle_filters palette_refresh palette_clear_filters change_time_range
                     palette_copy_exchange_url]

  # Command palette: refresh the active tab component
  def handle_event("palette_refresh", _params, socket) do
    refresh_active_tab(socket.assigns.active_tab, socket.assigns.paused_at)
    {:noreply, socket}
  end

  # Tab component mapping for all tabs (including passthrough)
  @all_tabs %{
    "http" => {AlterneraWeb.ProxyMonitor.HttpTab, "http-tab"},
    "websocket" => {AlterneraWeb.ProxyMonitor.WebSocketTab, "websocket-tab"},
    "websocket_messages" =>
      {AlterneraWeb.ProxyMonitor.WebSocketMessagesTab, "websocket-messages-tab"},
    "ssl_errors" => {AlterneraWeb.ProxyMonitor.SSLErrorsTab, "ssl-errors-tab"},
    "passthrough" => {AlterneraWeb.ProxyMonitor.PassthroughTab, "passthrough-tab"},
    "metrics" => {AlterneraWeb.ProxyMonitor.MetricsTab, "metrics-tab"},
    "connections" => {AlterneraWeb.ProxyMonitor.ConnectionsTab, "connections-tab"}
  }

  # Command palette: clear filters on the active tab component
  def handle_event("palette_clear_filters", _params, socket) do
    case Map.get(@all_tabs, socket.assigns.active_tab) do
      {module, id} -> send_update(module, id: id, clear_filters: true)
      nil -> :ok
    end

    {:noreply, socket}
  end

  # Command palette: switch connections inbound/outbound subtab
  def handle_event("switch_connections_subtab", %{"subtab" => subtab}, socket)
      when subtab in ["inbound", "outbound"] do
    url_params = Map.put(socket.assigns.url_params, "connection_subtab", subtab)
    {:noreply, push_patch(socket, to: build_current_uri(url_params))}
  end

  # Command palette: copy exchange URL to clipboard
  def handle_event("palette_copy_exchange_url", %{"exchange_id" => exchange_id}, socket) do
    case Ash.get(Alternera.Proxy.HttpExchange, exchange_id,
           actor: socket.assigns.current_user,
           tenant: socket.assigns.current_tenant_id
         ) do
      {:ok, exchange} ->
        # Use the stored URL directly — it already includes scheme, host, port (if
        # non-standard), and path, so no manual reconstruction is needed.
        {:noreply, push_event(socket, "copy_to_clipboard", %{text: exchange.url})}

      {:error, error} ->
        Logger.error("Failed to fetch exchange #{exchange_id} for URL copy: #{inspect(error)}")
        {:noreply, socket}
    end
  end

  def handle_event("toggle_pause", _params, socket) do
    # Stamp the anchor here rather than in handle_params: the instant the user
    # asked for is the one the view must freeze at.
    new_paused_at = if socket.assigns.paused_at, do: nil, else: FrozenWindow.anchor_now()

    # Update URL with the new anchor - this will trigger handle_params which will:
    # 1. Update the paused_at/paused assigns
    # 2. Notify StreamBuffer of the pause state change
    url_params = FrozenWindow.put_param(socket.assigns.url_params, new_paused_at)
    path = build_current_uri(url_params)

    {:noreply, push_patch(socket, to: path)}
  end

  # Forward timeline_zoom from JS hook to the MetricsTab component
  # (pushEvent from hooks always targets the parent LiveView, not the component)
  def handle_event("timeline_zoom", params, socket) do
    send_update(AlterneraWeb.ProxyMonitor.MetricsTab,
      id: "metrics-tab",
      timeline_zoom: params
    )

    {:noreply, socket}
  end

  def handle_event("run_gc", _params, socket) do
    :erlang.garbage_collect(self())
    {:memory, memory} = Process.info(self(), :memory)
    {:noreply, assign(socket, :memory_usage, navbar_memory(format_memory(memory)))}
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

  def handle_event("toggle_details_group", %{"group" => group}, socket)
      when group in @details_groups do
    groups = socket.assigns.details_collapsed_groups

    groups =
      if group in groups, do: List.delete(groups, group), else: groups ++ [group]

    url_params =
      if groups == [] do
        Map.delete(socket.assigns.url_params, "details_collapsed")
      else
        Map.put(socket.assigns.url_params, "details_collapsed", Enum.join(groups, ","))
      end

    {:noreply, push_patch(socket, to: build_current_uri(url_params))}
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
  # (HttpTab, PassthroughTab, WebSocketTab, WebSocketMessagesTab, SSLErrorsTab)
  # now handles its own filters, pagination, time ranges, and row expansion/collapse.

  # Tab component mapping for row expansion events
  @row_expansion_tabs %{
    "http" => {AlterneraWeb.ProxyMonitor.HttpTab, "http-tab"},
    "websocket" => {AlterneraWeb.ProxyMonitor.WebSocketTab, "websocket-tab"},
    "websocket_messages" =>
      {AlterneraWeb.ProxyMonitor.WebSocketMessagesTab, "websocket-messages-tab"},
    "ssl_errors" => {AlterneraWeb.ProxyMonitor.SSLErrorsTab, "ssl-errors-tab"},
    "connections" => {AlterneraWeb.ProxyMonitor.ConnectionsTab, "connections-tab"}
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

  # Forward download_body event to the active tab component
  def handle_event("download_body", params, socket) do
    case Map.get(@all_tabs, socket.assigns.active_tab) do
      {module, id} ->
        send_update(module, [{:id, id}, {:download_body, params}])

      nil ->
        :ok
    end

    {:noreply, socket}
  end

  # The ‹ › beside every tab's Time Range — see `AlterneraWeb.Periods`.
  # Today, This week, This month and a rolling range step to the window
  # before or after, kept as `time_at`; a custom range moves its dates. The
  # tabs share the range, so it is stepped here, and `handle_params` hands
  # the new window to the tab on show as it does any range change.
  def handle_event("step_range", %{"dir" => dir}, socket) do
    %{time_range: range, time_anchor: anchor, date_from: from, date_to: to, timezone: tz} =
      socket.assigns

    params =
      case Periods.step_target(range, anchor, from, to, tz, dir) do
        {:anchor, anchor} -> %{"time_at" => Periods.to_param(anchor)}
        {:dates, date_from, date_to} -> %{"date_from" => date_from, "date_to" => date_to}
        nil -> nil
      end

    if params do
      url_params =
        socket.assigns.url_params
        |> Map.merge(params)
        |> put_time_anchor_param(params)

      {:noreply, push_patch(socket, to: build_current_uri(url_params), replace: true)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("change_time_range", %{"time_range" => "custom"}, socket) do
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", "custom")
      |> Map.delete("time_at")
      |> Map.put("date_from", socket.assigns.date_from)
      |> Map.put("date_to", socket.assigns.date_to)

    {:noreply, push_patch(socket, to: build_current_uri(updated_params))}
  end

  def handle_event("change_time_range", %{"time_range" => time_range_str}, socket) do
    # Update URL params only — do NOT pre-assign :time_range here.
    # handle_params will detect the change and call apply_time_range_update,
    # which sends set_time_range to the active tab component.
    updated_params =
      socket.assigns.url_params
      |> Map.put("time_range", time_range_str)
      |> Map.delete("time_at")
      |> Map.delete("date_from")
      |> Map.delete("date_to")

    {:noreply, push_patch(socket, to: build_current_uri(updated_params))}
  end

  # add_host_to_ignore and ignore_domain moved to HttpTab

  # record_passthrough_host and record_passthrough_domain moved to PassthroughTab
  # create_mock/assertion/probe events go directly to HttpTab via target={@myself}

  # Body display events - these are handled by JavaScript hooks but may bubble up
  # when triggered from dynamic content. Just acknowledge and return.
  def handle_event("prettify_body", _params, socket), do: {:noreply, socket}
  def handle_event("show_raw_body", _params, socket), do: {:noreply, socket}
  def handle_event("expand_nested_json", _params, socket), do: {:noreply, socket}

  # Handle both param formats (hyphen and underscore) for compatibility
  def handle_event("view_ws_messages", params, socket) do
    session_id = params["session-id"] || params["session_id"]

    Logger.info("[View Messages] Navigating to websocket_messages tab for session: #{session_id}")

    # Navigate via URL so the tab switch AND the session filter survive
    # reload/share; handle_params switches the tab and the messages tab reads
    # session_id from its initial filters. Other message-tab filter keys are
    # cleared so the view shows exactly this session's messages.
    url_params =
      socket.assigns.url_params
      |> Map.drop(@tab_filter_keys.websocket_messages_tab)
      |> Map.put("monitor_tab", "websocket_messages")
      |> Map.put("session_id", session_id)

    {:noreply, push_patch(socket, to: build_current_uri(url_params))}
  end

  # extract_cert_from_exchange moved to HttpTab
  # Test creation helpers (convert_headers_to_structured_list, handle_create_test, etc.)
  # moved to HttpTab

  # In-memory filter_by_* functions removed - HttpTab handles its own filtering
  # via exchange_passes_filters? function
  # Note: Size filter parsing/validation functions removed - HttpTab owns filter validation

  # VisibilityHook callbacks for tab visibility changes
  defp on_tab_hidden(socket) do
    Logger.debug("[ProxyMonitor] Tab hidden - pausing real-time updates")

    # Pause all tenant-specific stream types
    if tenant_id = socket.assigns[:current_tenant_id] do
      tenant_streams = SubscriptionHelpers.all_tenant_streams(tenant_id)

      for stream_type <- tenant_streams do
        Alternera.StreamBuffer.update_pause_state(self(), stream_type, true)
      end
    end

    assign(socket, :tab_hidden, true)
  end

  defp on_tab_visible(socket) do
    # Reset dropped message tracking when becoming visible again
    # Any drops that happened while hidden are expected behavior, not errors
    socket = reset_dropped_message_tracking(socket)

    # Resume streams (only unpause if the manual pause is not active)
    if tenant_id = socket.assigns[:current_tenant_id] do
      unless socket.assigns.paused do
        tenant_streams = SubscriptionHelpers.all_tenant_streams(tenant_id)

        for stream_type <- tenant_streams do
          Alternera.StreamBuffer.update_pause_state(self(), stream_type, false)
        end

        # Re-assert which streams we want delivered; the resume above is what
        # clears the pause, this only narrows delivery to the visible tab.
        active_streams =
          SubscriptionHelpers.streams_for_tab(socket.assigns.active_tab, tenant_id)

        Alternera.StreamBuffer.update_active_streams(self(), active_streams)
      end
    end

    # Refresh active tab data when becoming visible again (only if not manually paused)
    # This ensures the view is updated with the latest data when the user returns to the tab
    # Each tab will check if on page 1 before actually refreshing
    unless socket.assigns.paused do
      refresh_active_tab(socket.assigns.active_tab, socket.assigns.paused_at)
    end

    socket
  end

  # Reset all dropped message tracking counters when tab becomes visible
  # This prevents showing notifications for drops that happened while hidden
  defp reset_dropped_message_tracking(socket) do
    tenant_id = socket.assigns[:current_tenant_id]

    if tenant_id do
      tenant_streams = SubscriptionHelpers.all_tenant_streams(tenant_id)
      now = System.system_time(:second)

      # Build fresh drop notification state for all streams
      new_drop_state =
        Enum.reduce(tenant_streams, %{}, fn stream_type, acc ->
          Map.put(acc, stream_type, %{dropped: 0, last_notified: now})
        end)

      socket
      # Reset the main UI counter - drops while hidden are expected, not "high load"
      |> assign(:dropped_messages, 0)
      # Ignore the next batch's dropped count for ALL streams (accumulated while hidden)
      |> assign(:ignore_dropped_for_streams, MapSet.new(tenant_streams))
      # Reset consolidated drop notification state
      |> assign(:drop_notification_state, new_drop_state)
    else
      socket
    end
  end

  # Row expansion event forwarding helper
  defp forward_row_event(active_tab, action, row_id) do
    case Map.get(@row_expansion_tabs, active_tab) do
      {module, id} -> send_update(module, [{:id, id}, {action, row_id}])
      nil -> :ok
    end
  end

  # Refresh active tab when becoming visible again
  # The anchor travels with the refresh rather than being read from the
  # component's assigns: the resume flips it to nil in the same operation that
  # sends this, so a component reading its own stale copy would reload against
  # the window it was just released from.
  defp refresh_active_tab(active_tab, paused_at) do
    case Map.get(@all_tabs, active_tab) do
      {module, id} -> send_update(module, [{:id, id}, {:refresh, true}, {:paused_at, paused_at}])
      nil -> :ok
    end
  end

  # The tabs whose statistics panel is read from the database. Each health
  # check hands the active one a tick, and the tab decides whether its
  # statistics are old enough to read again (StatsRefresh). The tick carries
  # its own monotonic time rather than leaving the tab to read the clock, so
  # the decision is made against the moment the tick was sent.
  @stats_tick_tabs ~w(http websocket connections)

  defp send_stats_tick(active_tab) when active_tab in @stats_tick_tabs do
    {module, id} = Map.fetch!(@all_tabs, active_tab)
    send_update(module, id: id, stats_tick: System.monotonic_time(:millisecond))
  end

  defp send_stats_tick(_active_tab), do: :ok

  # SSL skip list helper functions moved to HttpTab

  defp parse_details_collapsed(str) when is_binary(str) do
    str |> String.split(",", trim: true) |> Enum.filter(&(&1 in @details_groups))
  end

  defp parse_details_collapsed(_), do: []

  # Parse a boolean toggle from URL params (the statistics panel)
  defp parse_bool_param(nil), do: false
  defp parse_bool_param(""), do: false
  defp parse_bool_param("true"), do: true
  defp parse_bool_param("false"), do: false
  defp parse_bool_param(value) when is_boolean(value), do: value
  defp parse_bool_param(_), do: false

  # Delegate to shared helper modules
  defp load_filters_from_params(params, defaults),
    do: FilterHelpers.load_http_filters_from_params(params, defaults)

  defp build_current_uri(params), do: UrlHelpers.build_current_uri(params)

  defp build_monitor_path_with_tab(socket, tab),
    do: UrlHelpers.build_monitor_path_with_tab(socket.assigns.url_params, tab)

  # Delegate memory formatting to shared helper
  defp format_memory(bytes), do: FormatHelpers.format_bytes(bytes)

  # The page bar's memory readout is off unless :show_navbar_memory is set, and the
  # layout renders nothing for it when it is off — but handing it the number
  # anyway is NOT free. `Layouts.app` is a function component, so its assigns
  # map is rebuilt from the call-site attrs on every invocation; every nav href
  # and class it derives in its own body (monitor_query, current_path, …) hits
  # the "key absent" branch of Phoenix.Component.assign/3 and is marked changed.
  # One changing attr therefore re-renders the WHOLE sidebar — measured at 4.2 KB
  # per health tick, every 5s, for a readout nobody can see. Every other LiveView
  # skips its memory timer entirely when the flag is off; the monitor's health
  # tick has to run regardless, so it drops the value here instead.
  defp navbar_memory(memory_formatted) do
    if Application.get_env(:alternera, :show_navbar_memory, false) do
      memory_formatted
    end
  end

  # Body display helper functions (find_record_by_id_and_type_from_db, extract_body_display_params,
  # extract_body_type_from_id, get_record_displayable_content, get_websocket_payload,
  # check_nested_json, detect_nested_json_for_prettify, build_prettify_event_payload,
  # expand_nested_json_content) moved to HttpTab

  # passes_all_filters removed - HttpTab handles its own filtering

  # StreamBuffer batch processing functions (T029)

  # Extract base stream type from tenant-specific stream type for routing
  defp process_stream_batch(socket, stream_type, batch) when is_atom(stream_type) do
    base_type = SubscriptionHelpers.extract_base_stream_type(stream_type)
    process_stream_batch_by_type(socket, base_type, batch)
  end

  defp process_stream_batch_by_type(socket, :http_exchanges, batch) do
    # Update message count for rate calculation
    socket = update(socket, :message_count, &(&1 + length(batch.messages)))

    # Forward batch to HttpTab if active
    if socket.assigns.active_tab == "http" do
      send_update(AlterneraWeb.ProxyMonitor.HttpTab,
        id: "http-tab",
        http_batch: batch
      )
    end

    socket
  end

  defp process_stream_batch_by_type(socket, :websocket_messages, batch) do
    # Forward batch to WebSocketMessagesTab if active
    if socket.assigns.active_tab == "websocket_messages" do
      send_update(AlterneraWeb.ProxyMonitor.WebSocketMessagesTab,
        id: "websocket-messages-tab",
        ws_message_batch: batch
      )
    end

    socket
  end

  defp process_stream_batch_by_type(socket, :certificate_errors, batch) do
    # Forward batch to SSLErrorsTab if active
    if socket.assigns.active_tab == "ssl_errors" do
      send_update(AlterneraWeb.ProxyMonitor.SSLErrorsTab,
        id: "ssl-errors-tab",
        error_batch: batch
      )
    end

    socket
  end

  defp process_stream_batch_by_type(socket, :pipeline_executions, _batch) do
    # Pipeline executions are shown on the Pipelines page (Executions tab).
    # The monitor still subscribes to the shared tenant stream list but never
    # activates this stream, so any stray batch is ignored.
    socket
  end

  defp process_stream_batch_by_type(socket, :passthrough_stats, batch) do
    # Forward batch to PassthroughTab if active
    if socket.assigns.active_tab == "passthrough" do
      send_update(AlterneraWeb.ProxyMonitor.PassthroughTab,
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

  defp process_stream_batch_by_type(socket, :websocket_sessions, batch) do
    # Forward sessions to WebSocketTab if active
    if socket.assigns.active_tab == "websocket" do
      Enum.each(batch.messages, fn message ->
        case message do
          {event, session}
          when event in [:websocket_session_created, :websocket_session_updated] ->
            if should_handle_ws_session?(socket, session) do
              send_update(AlterneraWeb.ProxyMonitor.WebSocketTab,
                id: "websocket-tab",
                websocket_session: session,
                session_event: event
              )
            end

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

  defp process_stream_batch_by_type(socket, :metrics_snapshots, batch) do
    # Forward batch to MetricsTab if active
    if socket.assigns.active_tab == "metrics" do
      # Process each snapshot in the batch
      Enum.each(batch.messages, fn message ->
        case message do
          {:metrics_snapshot, snapshot_data} ->
            send_update(AlterneraWeb.ProxyMonitor.MetricsTab,
              id: "metrics-tab",
              new_snapshot: snapshot_data
            )

          _ ->
            :ok
        end
      end)
    end

    socket
  end

  defp process_stream_batch_by_type(socket, :pool_stats, batch) do
    # Forward pool stats to MetricsTab if active
    if socket.assigns.active_tab == "metrics" do
      # Process each pool stats update in the batch (usually just one)
      Enum.each(batch.messages, fn message ->
        case message do
          {:pool_stats_update, pool_stats_data} ->
            send_update(AlterneraWeb.ProxyMonitor.MetricsTab,
              id: "metrics-tab",
              pool_stats_update: pool_stats_data
            )

          _ ->
            :ok
        end
      end)
    end

    socket
  end

  defp process_stream_batch_by_type(socket, :inbound_connections, batch) do
    if socket.assigns.active_tab == "connections" do
      send_update(AlterneraWeb.ProxyMonitor.ConnectionsTab,
        id: "connections-tab",
        inbound_batch: batch
      )
    end

    socket
  end

  defp process_stream_batch_by_type(socket, :outbound_connections, batch) do
    if socket.assigns.active_tab == "connections" do
      send_update(AlterneraWeb.ProxyMonitor.ConnectionsTab,
        id: "connections-tab",
        outbound_batch: batch
      )
    end

    socket
  end

  # Update rate limit stats from StreamBuffer messages
  defp update_rate_limit_stats(socket, data) do
    updated_stats = RateLimitHelpers.update_stats(socket.assigns.rate_limit_stats, data)
    assign(socket, :rate_limit_stats, updated_stats)
  end

  # Mount helpers - extracted to reduce mount/3 complexity

  defp load_user_preferences(nil) do
    %{auto_pause_enabled: false, pause_on_focus_lost: true, timezone: "UTC"}
  end

  defp load_user_preferences(current_user) do
    %{
      auto_pause_enabled: current_user.auto_pause_on_expand || false,
      pause_on_focus_lost: current_user.pause_on_focus_lost != false,
      timezone: TimezoneHelpers.user_timezone(current_user)
    }
  end

  # What the tab on screen can show while the database is away.
  defp away_title("passthrough"), do: "Passthrough waits for the database"
  defp away_title("metrics"), do: "Only this instance, as it is now"
  defp away_title(_tab), do: "Only the traffic as it passes"

  defp away_text("passthrough"),
    do: "The hosts and their totals are added up from the database."

  defp away_text("metrics"),
    do: "The pools are shown live. What was measured over time waits for the database."

  defp away_text(_tab) do
    "New traffic is shown here. Statistics, what passed earlier and the details of a row " <>
      "wait for the database."
  end

  defp load_tenant_settings(nil) do
    %{
      tenant_id: nil,
      recording_mode: :record_all,
      rate_limit_stats: RateLimitHelpers.load_rate_limit_stats(nil),
      mask_headers: Settings.get_mask_headers(nil),
      mask_query_params: Settings.get_mask_query_params(nil)
    }
  end

  defp load_tenant_settings(current_user) do
    tenant_id = current_user.current_tenant_id

    recording_mode =
      if tenant_id do
        Settings.get_recording_mode(tenant_id)
      else
        :record_all
      end

    %{
      tenant_id: tenant_id,
      recording_mode: recording_mode,
      rate_limit_stats: RateLimitHelpers.load_rate_limit_stats(tenant_id),
      mask_headers: Settings.get_mask_headers(tenant_id),
      mask_query_params: Settings.get_mask_query_params(tenant_id)
    }
  end

  # The parameters with their time range no wider than Live shows, and what
  # the page says about it (`RangeLimit.params/3`), with the range asked for,
  # for the link to Search.
  defp limit_range(params, limit, timezone) do
    case RangeLimit.params(params, limit, timezone) do
      {params, nil} ->
        {params, nil}

      {limited, change} ->
        asked = Map.take(params, ~w(time_range time_at date_from date_to))
        {limited, %{change: change, asked: asked}}
    end
  end

  defp keep_time_range(params, current) do
    if params["time_range"] in [nil, ""] and current,
      do: Map.put(params, "time_range", to_string(current)),
      else: params
  end

  # The notice stays for as long as the range it is about: a filter or an
  # expanded row patches the URL with the shortened range, which needs none.
  defp put_range_notice(socket, nil, false), do: socket

  defp put_range_notice(socket, notice, _range_changed?),
    do: assign(socket, :range_notice, notice)

  # Search's type of record for each tab; what Passthrough and Metrics show
  # is not searched.
  @search_types %{
    "http" => "http",
    "websocket" => "websocket_sessions",
    "websocket_messages" => "websocket_messages",
    "connections" => "inbound_connections",
    "ssl_errors" => "ssl_errors"
  }

  # Search for the range that was asked for, on the tab's own type of record
  # and for the tenant on show: without one Search opens the user's default.
  defp range_search_path(_tab, nil, _tenant_id), do: nil

  defp range_search_path(tab, %{asked: asked}, tenant_id) do
    if type = @search_types[tab] do
      asked = Map.put(asked, "search_type", type)
      asked = if tenant_id, do: Map.put(asked, "tenant_id", tenant_id), else: asked
      "/search?" <> URI.encode_query(asked)
    end
  end

  attr :notice, :map, required: true
  attr :limit, :integer, required: true
  attr :search_path, :any, required: true

  defp range_limit_notice(assigns) do
    ~H"""
    <.callout
      :if={@notice}
      id="monitor-range-notice"
      kind={:info}
      size={:sm}
      class="mb-4"
      role="status"
    >
      <:title>Time range shortened to {RangeLimit.label(@limit)}</:title>
      Live shows at most {RangeLimit.label(@limit)} at a time for this tenant{range_change(
        @notice.change
      )}
      <span :if={@search_path}>
        For the whole range, use <.link navigate={@search_path} class="underline">Search</.link>.
      </span>
    </.callout>
    """
  end

  defp range_change({:from, date_from}) do
    from =
      date_from
      |> DatetimeHelpers.parse_datetime("Etc/UTC")
      |> Calendar.strftime("%-d %b %Y %H:%M")

    ", so it starts at #{from}. To look further back, move the end first."
  end

  defp range_change({:range, minutes}),
    do: ", so these are the last #{RangeLimit.label(minutes)} of the range."

  defp parse_mount_params(params) do
    filters = load_filters_from_params(params, FilterHelpers.default_http_filters())
    time_range = DatetimeHelpers.parse_time_range(Map.get(params, "time_range"), 60)
    time_at = Map.get(params, "time_at")
    date_from = Map.get(params, "date_from", "")
    date_to = Map.get(params, "date_to", "")
    active_tab = Map.get(params, "monitor_tab", "http")
    stats_collapsed = parse_bool_param(Map.get(params, "stats_collapsed"))
    filters_collapsed = params["monitor_filters_collapsed"] != "false"
    paused_at = FrozenWindow.parse(params)
    metric_timeline_graph = Map.get(params, "metric_timeline_graph", "response_time")
    metric_timeline_node = Map.get(params, "metric_timeline_node", "")

    url_params =
      build_url_params(
        params,
        active_tab,
        time_range,
        stats_collapsed,
        filters_collapsed,
        paused_at,
        date_from,
        date_to
      )

    current_uri = build_current_uri(url_params)

    %{
      filters: filters,
      time_range: time_range,
      time_at: time_at,
      date_from: date_from,
      date_to: date_to,
      active_tab: active_tab,
      stats_collapsed: stats_collapsed,
      filters_collapsed: filters_collapsed,
      paused_at: paused_at,
      metric_timeline_graph: metric_timeline_graph,
      metric_timeline_node: metric_timeline_node,
      url_params: url_params,
      current_uri: current_uri
    }
  end

  defp assign_base_settings(socket, current_user, user_prefs, tenant_settings) do
    # Mount only: the role checks below answer from the memberships the
    # mount resolved the tenant from (`LiveUserAuth`) instead of one read each.
    memberships = socket.assigns[:mount_memberships]

    socket
    |> assign(:page_title, "Live")
    |> assign(:current_scope, current_user)
    |> assign(:current_tenant_id, tenant_settings.tenant_id)
    |> assign(:recording_mode, tenant_settings.recording_mode)
    |> assign(
      :performance_metrics_enabled,
      Alternera.Licensing.feature_enabled?(:metrics)
    )
    |> assign(:rate_limit_stats, tenant_settings.rate_limit_stats)
    |> assign(:auto_pause_enabled, user_prefs.auto_pause_enabled)
    |> assign(:pause_on_focus_lost, user_prefs.pause_on_focus_lost)
    |> assign(:timezone, user_prefs.timezone)
    |> MaskingReveal.assign_masking(current_user, tenant_settings.tenant_id, memberships)
    # Read here and on a tenant change, never per render. HttpTab reads it
    # again before it acts on a create event.
    |> assign(
      :can_create_test,
      TestWriteAccess.granted?(
        TestWriteAccess.check(current_user, tenant_settings.tenant_id, memberships)
      )
    )
    |> assign(
      :can_create_pipeline,
      PipelineWriteAccess.granted?(
        PipelineWriteAccess.check(current_user, tenant_settings.tenant_id, memberships)
      )
    )
    # The replay modal's link to the auth profiles, on the tenant page.
    |> assign(
      :is_tenant_admin,
      SystemsComponents.can_admin?(current_user, tenant_settings.tenant_id, memberships)
    )
    |> assign(:mask_headers, tenant_settings.mask_headers)
    |> assign(:mask_query_params, tenant_settings.mask_query_params)
  end

  defp assign_url_state(socket, mount_params) do
    socket
    |> assign(:current_uri, mount_params.current_uri)
    |> assign(:url_params, mount_params.url_params)
    |> assign_new(:return_to, fn -> mount_params.current_uri end)
    |> assign(:filters, mount_params.filters)
    |> assign(quick_counts: %{}, next_quick_counts: nil, quick_counts_held?: false)
    |> assign_pause(mount_params.paused_at)
    |> assign(:auto_paused, false)
    |> assign(:pending_updates, 0)
    |> assign(:date_from, mount_params.date_from)
    |> assign(:date_to, mount_params.date_to)
    |> assign(:active_tab, mount_params.active_tab)
    # Counts entries into a tab, so a stream tab can tell a fresh component
    # from one whose state outlived a trip to another tab (see TabVisit).
    |> assign(:tab_visit, 0)
    |> assign(:stats_collapsed, mount_params.stats_collapsed)
    |> assign(:filters_collapsed, mount_params.filters_collapsed)
    |> assign(:time_range, mount_params.time_range)
    # An earlier window the range's ‹ › stepped back to — see `Periods`.
    |> assign(
      :time_anchor,
      Periods.parse_anchor(
        mount_params.time_range,
        mount_params.time_at,
        socket.assigns[:timezone]
      )
    )
    |> assign(:metric_timeline_graph, mount_params.metric_timeline_graph)
    |> assign(:metric_timeline_node, mount_params.metric_timeline_node)
    |> assign(:ws_session_filters, FilterHelpers.default_ws_session_filters())
    |> assign(:ws_message_filters, FilterHelpers.default_ws_message_filters())
  end

  defp assign_stream_state(socket) do
    now = System.system_time(:millisecond)

    socket
    |> assign(:message_count, 0)
    |> assign(:mount_time, now)
    |> assign(:last_health_check_time, now)
    |> assign(:dropped_messages, 0)
    |> assign(:recording_shed, %{})
    |> assign(:ignore_dropped_for_streams, MapSet.new())
    |> assign(:drop_notification_state, %{})
    |> assign(:message_queue_len, 0)
    |> assign(:memory_usage, navbar_memory("0 KB"))
  end

  defp maybe_subscribe_on_connect(socket, tenant_id) do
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
  end

  # Handle params helpers - extracted to reduce handle_params complexity

  defp maybe_handle_pause_changed(socket, false, _new_paused_at), do: socket

  defp maybe_handle_pause_changed(socket, true, new_paused_at) do
    socket
    |> apply_stream_pause(FrozenWindow.paused?(new_paused_at))
    |> maybe_refresh_for_anchor(socket.assigns.paused_at, new_paused_at)
    |> assign_pause(new_paused_at)
  end

  # Every anchor change needs a re-read. Resuming lifts the ceiling (live
  # broadcasts only carry what arrives from now on, so what accumulated during
  # the pause would stay invisible), and landing on a different anchor — a
  # shared frozen link, or browser history — swaps the window out entirely.
  #
  # Pausing is here too, even though the rows on screen already predate the
  # anchor: a tab component's own `paused_at` copy arrives through this path
  # and nowhere else, so skipping it left every tab believing it was still
  # live. The metrics timeline is where that shows — it advances its window on
  # the wall clock, and without the anchor it keeps scrolling past a view the
  # user has frozen.
  defp maybe_refresh_for_anchor(socket, anchor, anchor), do: socket

  defp maybe_refresh_for_anchor(socket, _previous_anchor, new_paused_at) do
    # The new anchor, not the socket's: this runs before assign_pause/2, so the
    # socket still carries the one being left behind.
    refresh_active_tab(socket.assigns.active_tab, new_paused_at)
    socket
  end

  # Pause is global: every stream the tenant broadcasts stops, not just the
  # active tab's. Anything less leaves the other tabs live behind a paused UI.
  defp apply_stream_pause(socket, paused) do
    tenant_id = socket.assigns[:current_tenant_id]

    if tenant_id do
      tenant_id
      |> SubscriptionHelpers.all_tenant_streams()
      |> Enum.each(&Alternera.StreamBuffer.update_pause_state(self(), &1, paused))
    end

    socket
  end

  # Single writer for pause state: the anchor is the truth, `paused` is the
  # boolean the templates and child components read.
  defp assign_pause(socket, paused_at) do
    socket
    |> assign(:paused_at, paused_at)
    |> assign(:paused, FrozenWindow.paused?(paused_at))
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
    %{
      new_time_range: new_time_range,
      new_time_anchor: new_time_anchor,
      new_date_from: new_date_from,
      new_date_to: new_date_to,
      url_params: url_params
    } = opts

    current_uri = build_current_uri(url_params)

    # Notify the active tab component so it reloads with the new time range
    case Map.get(@all_tabs, socket.assigns.active_tab) do
      {module, id} ->
        send_update(module,
          id: id,
          set_time_range: new_time_range,
          set_time_anchor: new_time_anchor,
          set_date_from: new_date_from,
          set_date_to: new_date_to
        )

      nil ->
        :ok
    end

    socket
    |> assign(:time_range, new_time_range)
    |> assign(:time_anchor, new_time_anchor)
    |> assign(:date_from, new_date_from)
    |> assign(:date_to, new_date_to)
    |> assign(:url_params, url_params)
    |> assign(:current_uri, current_uri)
    |> assign(:return_to, current_uri)
  end

  defp apply_http_filters_update(socket, false, _filters, _url_params), do: socket

  defp apply_http_filters_update(socket, true, filters, url_params) do
    # Note: Data loading removed - HttpTab handles its own data loading
    # Parent only syncs URL params; HttpTab owns its filter state, expanded_rows, etc.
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

    active_streams =
      SubscriptionHelpers.streams_for_tab(new_tab, socket.assigns.current_tenant.id)

    Alternera.StreamBuffer.update_active_streams(self(), active_streams)

    # Add newly-active streams to ignore set - any drops that accumulated
    # while this stream was inactive should not trigger notifications
    current_ignore = Map.get(socket.assigns, :ignore_dropped_for_streams, MapSet.new())
    new_ignore = MapSet.union(current_ignore, MapSet.new(active_streams))

    socket
    |> assign(:active_tab, new_tab)
    |> update(:tab_visit, &(&1 + 1))
    |> assign(:url_params, url_params)
    |> assign(:current_uri, current_uri)
    |> assign(:return_to, current_uri)
    |> assign(:ignore_dropped_for_streams, new_ignore)
  end

  # Note: apply_error_filters_update removed - SSLErrorsTab now handles its own filters
  # Note: apply_rules_filters_update removed - Applied Rules moved to the
  # Pipelines page (Executions tab)

  defp apply_ws_session_filters_update(socket, params) do
    ws_session_filters = %{
      "url" => Map.get(params, "ws_url", ""),
      "status" => Map.get(params, "ws_status", "all"),
      "upstream_host" => Map.get(params, "upstream_host", ""),
      "inbound_connection_id" => Map.get(params, "inbound_connection_id", "")
    }

    assign(socket, :ws_session_filters, ws_session_filters)
  end

  defp apply_ws_message_filters_update(socket, params) do
    ws_message_filters =
      FilterHelpers.load_ws_message_filters_from_params(
        params,
        FilterHelpers.default_ws_message_filters()
      )

    assign(socket, :ws_message_filters, ws_message_filters)
  end

  # Build URL params with time range handling
  defp build_url_params(
         params,
         active_tab,
         time_range,
         stats_collapsed,
         filters_collapsed,
         paused_at,
         date_from,
         date_to
       ) do
    time_range_str = if time_range == :custom, do: "custom", else: to_string(time_range)

    params
    |> Map.put("monitor_tab", active_tab)
    |> Map.put("time_range", time_range_str)
    |> Map.put("stats_collapsed", to_string(stats_collapsed))
    |> Map.put("monitor_filters_collapsed", to_string(filters_collapsed))
    |> FrozenWindow.put_param(paused_at)
    |> maybe_add_date_range(time_range, date_from, date_to)
  end

  # The anchor in the URL, or out of it while the range is on the current
  # window.
  defp put_time_anchor(params, nil), do: Map.delete(params, "time_at")
  defp put_time_anchor(params, anchor), do: Map.put(params, "time_at", Periods.to_param(anchor))

  # A tab picking a range sends `time_at` as "" (or a step sends nil), which
  # leaves the window it stepped back to.
  defp put_time_anchor_param(url_params, params) do
    if Map.get(params, "time_at") in [nil, ""] and Map.has_key?(params, "time_at"),
      do: Map.delete(url_params, "time_at"),
      else: url_params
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

  # Handle tenant change from URL parameter (per-tab tenant support)
  defp maybe_handle_tenant_change(socket, params) do
    new_tenant_id = Map.get(params, "tenant_id")
    current_tenant_id = socket.assigns[:current_tenant_id]

    # Only process if tenant_id is in URL and different from current
    cond do
      is_nil(new_tenant_id) or new_tenant_id == "" ->
        # No tenant_id in URL, keep current tenant
        socket

      new_tenant_id == current_tenant_id ->
        # Same tenant, no change needed
        socket

      true ->
        # Tenant changed - verify access and switch
        user = socket.assigns.current_user

        case AlterneraWeb.LiveUserAuth.resolve_tenant_from_params(params, user) do
          {:ok, tenant} ->
            Logger.info(
              "[ProxyMonitor] Switching tenant from #{current_tenant_id} to #{tenant.id}"
            )

            # Unsubscribe from old tenant's streams if connected
            if connected?(socket) and current_tenant_id do
              Alternera.StreamBuffer.unsubscribe(self())
              RecordingOutage.unsubscribe(current_tenant_id)
            end

            # Load new tenant settings
            mask_headers = Settings.get_mask_headers(tenant.id)
            mask_query_params = Settings.get_mask_query_params(tenant.id)
            recording_mode = Settings.get_recording_mode(tenant.id)
            rate_limit_stats = RateLimitHelpers.load_rate_limit_stats(tenant.id)

            # Update socket with new tenant context
            socket =
              socket
              |> assign(:current_tenant_id, tenant.id)
              |> assign(:current_tenant, tenant)
              |> assign(range_limit: RangeLimit.for_tenant(tenant), range_notice: nil)
              |> assign(
                :current_user,
                %{user | current_tenant: tenant, current_tenant_id: tenant.id}
              )
              |> assign(:mask_headers, mask_headers)
              |> assign(:mask_query_params, mask_query_params)
              |> assign(:recording_mode, recording_mode)
              |> assign(:rate_limit_stats, rate_limit_stats)
              # The permission is the viewer's in this tenant.
              |> MaskingReveal.assign_masking(user, tenant.id)
              |> assign(
                :can_create_test,
                TestWriteAccess.granted?(TestWriteAccess.check(user, tenant.id))
              )
              |> assign(
                :can_create_pipeline,
                PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, tenant.id))
              )
              |> assign(:is_tenant_admin, SystemsComponents.can_admin?(user, tenant.id, nil))

            # Subscribe to new tenant's streams if connected
            if connected?(socket) do
              subscribe_to_streams(socket, tenant.id)
            else
              socket
            end

          {:error, reason} ->
            Logger.warning(
              "[ProxyMonitor] Failed to switch tenant: #{reason}, keeping current tenant"
            )

            socket
        end
    end
  end

  # Subscribe to StreamBuffer and PubSub for real-time updates
  defp subscribe_to_streams(socket, nil) do
    Logger.warning("[ProxyMonitor] No tenant_id found - real-time updates disabled")

    assign(socket, :stream_buffer_ref, nil)
  end

  defp subscribe_to_streams(socket, tenant_id) do
    tenant_id_str = SubscriptionHelpers.normalize_tenant_id(tenant_id)
    tenant_streams = SubscriptionHelpers.all_tenant_streams(tenant_id)

    # Metrics snapshots are now also delivered via StreamBuffer (metrics_snapshots stream type)
    # Pass initial paused state from socket to StreamBuffer
    Alternera.StreamBuffer.subscribe(
      tenant_streams,
      self(),
      active_tab: socket.assigns.active_tab,
      paused: socket.assigns.paused
    )

    # Force unpause if not manually paused - this ensures streams are active
    # even if the visibility hook thinks the tab is hidden
    unless socket.assigns.paused do
      Enum.each(tenant_streams, fn stream_type ->
        Alternera.StreamBuffer.update_pause_state(self(), stream_type, false)
      end)
    end

    stream_buffer_ref = Process.monitor(Alternera.StreamBuffer)

    Logger.info(
      "[ProxyMonitor] Subscribed to StreamBuffer for tenant #{tenant_id_str}, paused=#{socket.assigns.paused}"
    )

    # Ignore drops in first batch from all streams - any drops that accumulated
    # before we connected are not relevant (expected during reconnect/restart)
    socket
    |> assign(:stream_buffer_ref, stream_buffer_ref)
    |> assign(:ignore_dropped_for_streams, MapSet.new(tenant_streams))
    |> put_recording_shed(RecordingShed.subscribe(tenant_id))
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

  # The quick filter the Status filter stands for; another status is none.
  defp quick_filter(status) do
    status = String.trim(status || "")
    Enum.find_value(@quick_statuses, "", fn {kind, term} -> if term == status, do: kind end)
  end
end
