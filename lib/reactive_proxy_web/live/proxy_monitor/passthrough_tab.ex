defmodule ReactiveProxyWeb.ProxyMonitor.PassthroughTab do
  @moduledoc """
  LiveComponent for the Passthrough tab in the Proxy Monitor.

  Displays passthrough traffic statistics including HTTPS passthrough,
  HTTP passthrough, fallback events, and rate-limited traffic.

  This component owns its data, filters, sorting, and pagination - the parent only
  handles routing real-time updates and URL synchronization.
  """

  use ReactiveProxyWeb, :live_component

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Proxy.PassthroughStatsCollector
  alias ReactiveProxy.Search.QueryBuilder
  alias ReactiveProxy.Settings
  alias ReactiveProxyWeb.Live.Shared.FrozenWindow
  alias ReactiveProxyWeb.ProxyMonitor.Shared.TabVisit

  import ReactiveProxyWeb.Components.PassthroughStatsComponent
  import ReactiveProxyWeb.NotificationHelpers

  @page_size 20

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:passthrough_stats, default_stats())
     |> assign(:hosts_data, empty_hosts_data())
     |> assign(:hosts_loading, false)
     |> assign(:hosts_page, 1)
     |> assign(:hosts_per_page, @page_size)
     |> assign(:new_hosts_count, 0)
     |> assign(:hosts_sort_by, :connection_count)
     |> assign(:hosts_sort_order, :desc)
     |> assign(:host_filter, "")
     |> assign(:protocol_filter, "")
     |> assign(:reason_filter, "")
     |> assign(:time_range, 60)
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     |> assign(:paused, false)
     |> assign(:paused_at, nil)
     |> assign(:pending_updates, 0)
     |> assign(:filter_errors, %{})
     |> assign(:passthrough_hosts_map, %{})
     |> stream(:passthrough_hosts, [])}
  end

  @impl true
  def update(%{passthrough_stats_update: stats}, socket) do
    {:ok, assign(socket, :passthrough_stats, stats)}
  end

  def update(%{passthrough_host_update: host_update}, socket) do
    socket = handle_host_update(socket, host_update)
    {:ok, socket}
  end

  def update(%{passthrough_batch: batch}, socket) do
    # Handle batched passthrough updates from parent
    socket = process_passthrough_batch(socket, batch)
    {:ok, socket}
  end

  def update(%{clear_filters: true}, socket) do
    {:ok, do_clear_passthrough_filters(socket)}
  end

  def update(%{set_time_range: :custom}, socket) do
    filter_errors =
      FilterHelpers.validate_date_range_fields(
        socket.assigns.filter_errors,
        socket.assigns.date_from,
        socket.assigns.date_to
      )

    socket =
      socket
      |> assign(:time_range, :custom)
      |> assign(:filter_errors, filter_errors)
      |> assign(:hosts_page, 1)

    socket =
      if map_size(filter_errors) == 0 do
        load_passthrough_data(socket)
      else
        socket
      end

    {:ok, socket}
  end

  def update(%{refresh: true} = assigns, socket) do
    # The parent sends the current anchor with the refresh; on resume it is
    # already nil there while this component's own copy still says paused.
    socket = assign(socket, :paused_at, assigns[:paused_at])

    # Refresh data when tab becomes visible again (after being paused/hidden)
    {:ok, load_passthrough_data(socket)}
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:current_user, assigns.current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:recording_mode, assigns[:recording_mode] || :record_all)
      |> assign(:stats_collapsed, assigns[:stats_collapsed] || false)
      |> assign(:filters_collapsed, assigns[:filters_collapsed] || false)
      # Parent tracks paused and pending_updates globally
      |> assign(:paused, assigns[:initial_paused] || false)
      |> assign(:paused_at, assigns[:paused_at])
      |> assign(:pending_updates, assigns[:pending_updates] || 0)
      |> maybe_initialize(assigns)

    {:ok, socket}
  end

  defp maybe_initialize(socket, assigns) do
    socket = TabVisit.reset_on_revisit(socket, assigns)

    if socket.assigns.initialized, do: socket, else: do_initialize(socket, assigns)
  end

  defp do_initialize(socket, assigns) do
    initial_time_range = assigns[:initial_time_range] || 60
    timezone = assigns[:timezone] || "UTC"
    raw_date_from = assigns[:initial_date_from] || ""
    raw_date_to = assigns[:initial_date_to] || ""

    {initial_date_from, initial_date_to} =
      initial_dates(raw_date_from, raw_date_to, initial_time_range, timezone)

    initial_filter_errors =
      initial_date_errors(initial_time_range, initial_date_from, initial_date_to)

    socket =
      socket
      |> assign(:initialized, true)
      |> assign(:host_filter, assigns[:initial_host_filter] || "")
      |> assign(:protocol_filter, assigns[:initial_protocol_filter] || "")
      |> assign(:reason_filter, assigns[:initial_reason_filter] || "")
      |> assign(:time_range, initial_time_range)
      |> assign(:date_from, initial_date_from)
      |> assign(:date_to, initial_date_to)
      |> assign(:filter_errors, initial_filter_errors)

    if map_size(initial_filter_errors) == 0, do: load_passthrough_data(socket), else: socket
  end

  defp initial_dates(date_from, date_to, :custom, timezone) do
    FilterHelpers.default_custom_date_range(date_from, date_to, timezone)
  end

  defp initial_dates(date_from, date_to, _time_range, _timezone), do: {date_from, date_to}

  defp initial_date_errors(:custom, date_from, date_to) do
    FilterHelpers.validate_date_range_fields(%{}, date_from, date_to)
  end

  defp initial_date_errors(_time_range, _date_from, _date_to), do: %{}

  # Event handlers - component owns all event handling

  @impl true
  def handle_event("toggle_pause", _params, socket) do
    new_paused = !socket.assigns.paused

    socket =
      if new_paused do
        assign(socket, :paused, true)
      else
        socket
        |> assign(:paused, false)
        |> assign(:pending_updates, 0)
        |> load_passthrough_data()
      end

    # Notify parent to update StreamBuffer pause state
    send(self(), {:passthrough_pause_changed, new_paused})

    {:noreply, socket}
  end

  def handle_event("toggle_filters", _params, socket) do
    notify_parent({:toggle_filters, nil})
    {:noreply, socket}
  end

  def handle_event("toggle_stats", _params, socket) do
    notify_parent({:toggle_stats, nil})
    {:noreply, socket}
  end

  def handle_event("refresh", _params, socket) do
    {:noreply, load_passthrough_data(socket)}
  end

  def handle_event("filter_hosts", params, socket) do
    host_filter = Map.get(params, "host_filter", "")
    protocol_filter = Map.get(params, "protocol_filter", "")
    reason_filter = Map.get(params, "reason_filter", "")

    filter_errors =
      if socket.assigns.time_range == :custom do
        FilterHelpers.validate_date_range_fields(
          %{},
          socket.assigns.date_from,
          socket.assigns.date_to
        )
      else
        %{}
      end

    socket =
      socket
      |> assign(:host_filter, host_filter)
      |> assign(:protocol_filter, protocol_filter)
      |> assign(:reason_filter, reason_filter)
      |> assign(:filter_errors, filter_errors)
      |> assign(:hosts_page, 1)

    socket =
      if map_size(filter_errors) == 0 do
        socket
        |> assign(:hosts_loading, true)
        |> load_hosts_data()
      else
        socket
      end

    notify_parent(
      {:url_params_changed,
       %{
         "host" => host_filter,
         "protocol" => protocol_filter,
         "reason" => reason_filter
       }}
    )

    {:noreply, socket}
  end

  def handle_event("sort_hosts", %{"field" => field, "direction" => direction}, socket) do
    field_atom = String.to_existing_atom(field)
    direction_atom = String.to_existing_atom(direction)

    socket =
      socket
      |> assign(:hosts_sort_by, field_atom)
      |> assign(:hosts_sort_order, direction_atom)
      |> assign(:hosts_loading, true)
      |> load_hosts_data()

    {:noreply, socket}
  end

  def handle_event("change_hosts_page", %{"page" => page_str}, socket) do
    page = String.to_integer(page_str)

    socket =
      socket
      |> assign(:hosts_page, page)
      |> assign(:hosts_loading, true)
      |> load_hosts_data()
      # Reset counter when navigating to page 1
      |> then(fn socket ->
        if page == 1 do
          assign(socket, :new_hosts_count, 0)
        else
          socket
        end
      end)

    {:noreply, socket}
  end

  def handle_event("change_time_range", %{"time_range" => "custom"}, socket) do
    timezone = socket.assigns.timezone

    {date_from, date_to} =
      FilterHelpers.default_custom_date_range(
        socket.assigns.date_from,
        socket.assigns.date_to,
        timezone
      )

    socket =
      socket
      |> assign(:time_range, :custom)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, %{})

    notify_parent(
      {:url_params_changed,
       %{"time_range" => "custom", "date_from" => date_from, "date_to" => date_to}}
    )

    {:noreply, socket}
  end

  def handle_event("change_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = String.to_integer(time_range_str)

    socket =
      socket
      |> assign(:time_range, time_range)
      |> assign(:hosts_page, 1)
      |> assign(:hosts_loading, true)
      |> load_passthrough_data()

    notify_parent({:url_params_changed, %{"time_range" => time_range_str}})

    {:noreply, socket}
  end

  def handle_event("change_passthrough_date_range", %{"date_from" => date_from}, socket) do
    handle_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_passthrough_date_range", %{"date_to" => date_to}, socket) do
    handle_date_range_change(socket, socket.assigns.date_from, date_to)
  end

  def handle_event("clear_passthrough_filters", _params, socket) do
    {:noreply, do_clear_passthrough_filters(socket)}
  end

  def handle_event("record_passthrough_host", %{"host" => host}, socket) do
    current_user = socket.assigns[:current_user]

    with {:ok, host} <- validate_host(host),
         {:ok, tenant_id} <- get_current_tenant_id(current_user),
         {:ok, tenant} <- Tenant.get_by_id(%{id: tenant_id}, actor: current_user),
         :ok <- check_host_not_in_recorded_list(host, tenant),
         {:ok, updated_tenant} <- add_host_to_recorded_list(tenant, host, current_user) do
      Settings.update_tenant_settings(tenant.id, updated_tenant)
      {:noreply, notify_recorded_host_added(socket, host)}
    else
      {:error, reason} ->
        {:noreply, notify_passthrough_error(socket, reason, %{entity: "Host", scope: :recorded})}
    end
  end

  def handle_event("record_passthrough_domain", %{"host" => host}, socket) do
    current_user = socket.assigns[:current_user]

    with {:ok, domain} <- extract_domain_from_host(host),
         {:ok, tenant_id} <- get_current_tenant_id(current_user),
         {:ok, tenant} <- Tenant.get_by_id(%{id: tenant_id}, actor: current_user),
         :ok <- check_domain_not_in_recorded_list(domain, tenant),
         {:ok, updated_tenant} <- add_domain_to_recorded_list(tenant, domain, current_user) do
      Settings.update_tenant_settings(tenant.id, updated_tenant)
      {:noreply, notify_recorded_domain_added(socket, domain)}
    else
      {:error, reason} ->
        {:noreply,
         notify_passthrough_error(socket, reason, %{entity: "Domain", scope: :recorded})}
    end
  end

  def handle_event("stop_ignoring_host", %{"host" => host}, socket) do
    current_user = socket.assigns[:current_user]

    with {:ok, host} <- validate_host(host),
         {:ok, tenant_id} <- get_current_tenant_id(current_user),
         {:ok, tenant} <- Tenant.get_by_id(%{id: tenant_id}, actor: current_user),
         {:ok, matching_entry} <- find_matching_ignored_entry(host, tenant),
         {:ok, updated_tenant} <- remove_from_ignored_hosts(tenant, matching_entry, current_user) do
      Settings.update_tenant_settings(tenant.id, updated_tenant)
      {:noreply, notify_stopped_ignoring(socket, matching_entry)}
    else
      {:error, reason} ->
        {:noreply,
         notify_passthrough_error(socket, reason, %{
           entity: "Host",
           scope: :ignored,
           subject: host
         })}
    end
  end

  def handle_event("stop_ignoring_domain", %{"host" => host}, socket) do
    current_user = socket.assigns[:current_user]

    with {:ok, domain} <- extract_domain_from_host(host),
         {:ok, tenant_id} <- get_current_tenant_id(current_user),
         {:ok, tenant} <- Tenant.get_by_id(%{id: tenant_id}, actor: current_user),
         {:ok, matching_entry} <- find_matching_ignored_domain_entry(domain, tenant),
         {:ok, updated_tenant} <- remove_from_ignored_hosts(tenant, matching_entry, current_user) do
      Settings.update_tenant_settings(tenant.id, updated_tenant)
      {:noreply, notify_stopped_ignoring(socket, matching_entry)}
    else
      {:error, reason} ->
        {:noreply, notify_passthrough_error(socket, reason, %{entity: "Domain", scope: :ignored})}
    end
  end

  # Private functions

  defp do_clear_passthrough_filters(socket) do
    notify_parent(
      {:url_params_changed,
       %{
         "host" => "",
         "protocol" => "",
         "reason" => ""
       }}
    )

    socket
    |> assign(:host_filter, "")
    |> assign(:protocol_filter, "")
    |> assign(:reason_filter, "")
    |> assign(:hosts_page, 1)
    |> assign(:hosts_loading, true)
    |> load_hosts_data()
  end

  defp default_stats do
    %{
      intentional: %{connections: 0, bytes_sent: 0, bytes_received: 0, hosts: %{}},
      http: %{
        requests: 0,
        avg_response_time_us: 0,
        requests_per_second: 0.0,
        status_codes: %{},
        hosts: %{},
        reasons: %{}
      },
      fallback: %{count: 0, fallback_rate: 0.0, reasons: %{}, hosts: %{}}
    }
  end

  defp empty_hosts_data do
    %{
      hosts: [],
      total: 0,
      page: 1,
      per_page: @page_size,
      sort_by: :connection_count,
      sort_order: :desc
    }
  end

  defp handle_date_range_change(socket, date_from, date_to) do
    filter_errors =
      FilterHelpers.validate_date_range_fields(socket.assigns.filter_errors, date_from, date_to)

    socket =
      socket
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)

    socket =
      if map_size(filter_errors) == 0 do
        socket
        |> assign(:hosts_page, 1)
        |> assign(:hosts_loading, true)
        |> load_passthrough_data()
      else
        socket
      end

    url_params = %{
      "host" => socket.assigns.host_filter,
      "protocol" => socket.assigns.protocol_filter,
      "reason" => socket.assigns.reason_filter,
      "date_from" => date_from,
      "date_to" => date_to
    }

    notify_parent({:url_params_changed, url_params})

    {:noreply, socket}
  end

  defp process_passthrough_batch(socket, batch) do
    # Process each message in the batch
    Enum.reduce(batch.messages, socket, fn message, acc_socket ->
      case message do
        {:passthrough_host_update, host_data} ->
          # Transform raw host data to host_entry format
          host_entry = build_host_entry(host_data)
          handle_host_update(acc_socket, host_entry)

        {:passthrough_stats_update, _stats} ->
          # Stats updates are handled separately by the parent (needs time_range context)
          acc_socket

        _ ->
          acc_socket
      end
    end)
  end

  defp build_host_entry(%{host: host, stats_type: type, metrics: metrics, timestamp: timestamp}) do
    %{
      id: "host-#{host}",
      host: host,
      type: type,
      types: if(type, do: [type], else: []),
      metrics: metrics,
      timestamp: timestamp,
      last_seen: timestamp,
      connection_count: Map.get(metrics, :connection_count, 0),
      request_count: Map.get(metrics, :request_count, 0),
      bytes_sent: Map.get(metrics, :bytes_sent, 0),
      bytes_received: Map.get(metrics, :bytes_received, 0),
      fallback_rate: Map.get(metrics, :fallback_rate, 0.0)
    }
  end

  defp build_host_entry(host_data) do
    # Fallback for already formatted host data
    host_data
  end

  defp handle_host_update(socket, host_update) do
    if socket.assigns.paused do
      assign(socket, :pending_updates, socket.assigns.pending_updates + 1)
    else
      # Only stream updates when on page 1 - otherwise just count new hosts
      if socket.assigns.hosts_page == 1 do
        # Ensure the host has an id
        host_entry =
          if Map.has_key?(host_update, :id) do
            host_update
          else
            Map.put(host_update, :id, "host-#{host_update.host}")
          end

        # Convert stats_type to types array if not already present
        host_entry =
          if Map.has_key?(host_entry, :types) do
            host_entry
          else
            stats_type = Map.get(host_entry, :stats_type)
            types = if stats_type, do: [stats_type], else: []
            Map.put(host_entry, :types, types)
          end

        # Only insert if host passes current filters
        if host_passes_filters?(host_entry, socket) do
          stream_insert(socket, :passthrough_hosts, host_entry, at: 0, limit: @page_size)
        else
          socket
        end
      else
        # Not on page 1 - just increment the new hosts counter
        update(socket, :new_hosts_count, &(&1 + 1))
      end
    end
  end

  defp host_passes_filters?(host, socket) do
    host_filter = socket.assigns.host_filter
    protocol_filter = socket.assigns.protocol_filter
    reason_filter = socket.assigns.reason_filter

    host_matches?(host, host_filter) and
      protocol_matches?(host, protocol_filter) and
      reason_matches?(host, reason_filter)
  end

  defp host_matches?(_host, ""), do: true
  defp host_matches?(_host, nil), do: true

  defp host_matches?(host, filter) do
    host_lower = String.downcase(Map.get(host, :host, ""))

    QueryBuilder.parse_or_terms(filter)
    |> Enum.any?(fn term -> String.contains?(host_lower, String.downcase(term)) end)
  end

  defp protocol_matches?(_host, ""), do: true
  defp protocol_matches?(_host, nil), do: true

  defp protocol_matches?(host, filter) do
    host_type = Map.get(host, :type)
    types = Map.get(host, :types, [])

    case filter do
      "https" -> host_type == :https_passthrough or :https_passthrough in types
      "http" -> host_type == :http_passthrough or :http_passthrough in types
      "fallback" -> host_type == :fallback or :fallback in types
      _ -> true
    end
  end

  defp reason_matches?(_host, ""), do: true
  defp reason_matches?(_host, nil), do: true

  defp reason_matches?(host, filter) do
    metrics = Map.get(host, :metrics, %{})
    reason = Map.get(metrics, :reason)

    case filter do
      "rate_limited_http" -> reason == :rate_limited_http or reason == "rate_limited_http"
      "normal" -> reason == nil or reason == :normal or reason == "normal"
      _ -> true
    end
  end

  defp notify_parent(msg) do
    send(self(), {:passthrough_tab, msg})
  end

  # Data loading functions

  defp load_passthrough_data(socket) do
    tenant_id = socket.assigns.tenant_id

    if tenant_id do
      time_range_minutes = get_effective_time_range(socket)

      # Load stats. The summary cards have to freeze with the host list below
      # them, or a paused tab shows totals that include traffic recorded after
      # the pause while the table underneath stays frozen.
      stats =
        PassthroughStatsCollector.get_stats_for_time_range(tenant_id, time_range_minutes,
          until: socket.assigns[:paused_at]
        )

      socket
      |> assign(:passthrough_stats, stats)
      |> load_hosts_data()
    else
      socket
    end
  end

  defp load_hosts_data(socket) do
    tenant_id = socket.assigns.tenant_id

    if tenant_id do
      opts = build_hosts_query_opts(socket)
      hosts_data = PassthroughStatsCollector.get_all_hosts(tenant_id, opts)

      # Add sorting and filter info to hosts_data for display
      hosts_data =
        Map.merge(hosts_data, %{
          sort_by: socket.assigns.hosts_sort_by,
          sort_order: socket.assigns.hosts_sort_order,
          host_filter: socket.assigns.host_filter,
          protocol_filter: socket.assigns.protocol_filter,
          reason_filter: socket.assigns.reason_filter
        })

      # Build the hosts map for tracking
      hosts_map =
        (hosts_data.hosts || [])
        |> Enum.map(fn host -> {host.id, host} end)
        |> Map.new()

      socket
      |> assign(:hosts_data, hosts_data)
      |> assign(:hosts_loading, false)
      |> assign(:passthrough_hosts_map, hosts_map)
      |> stream(:passthrough_hosts, hosts_data.hosts || [], reset: true)
    else
      assign(socket, :hosts_loading, false)
    end
  end

  defp build_hosts_query_opts(socket) do
    base_opts = [
      page: socket.assigns.hosts_page,
      per_page: socket.assigns.hosts_per_page,
      sort_by: socket.assigns.hosts_sort_by,
      sort_order: socket.assigns.hosts_sort_order,
      host_filter: socket.assigns.host_filter,
      protocol_filter: socket.assigns.protocol_filter,
      reason_filter: socket.assigns.reason_filter
    ]

    # Add date range or time range
    paused_at = socket.assigns[:paused_at]

    case socket.assigns.time_range do
      :custom ->
        {from_date, to_date} =
          socket |> calculate_date_range() |> FrozenWindow.cap_range(paused_at)

        if from_date && to_date do
          Keyword.merge(base_opts, from_date: from_date, to_date: to_date)
        else
          put_time_range(base_opts, 60, paused_at)
        end

      minutes when is_integer(minutes) ->
        put_time_range(base_opts, minutes, paused_at)
    end
  end

  # A relative range is resolved against "now" downstream, so while paused it is
  # sent as the absolute window anchored at the pause instead.
  defp put_time_range(opts, minutes, %DateTime{} = paused_at) do
    Keyword.merge(opts,
      from_date: DateTime.add(paused_at, -minutes, :minute),
      to_date: paused_at
    )
  end

  defp put_time_range(opts, minutes, _paused_at), do: Keyword.put(opts, :time_range, minutes)

  defp get_effective_time_range(socket) do
    case socket.assigns.time_range do
      :custom ->
        get_time_range_from_dates(
          socket.assigns.date_from,
          socket.assigns.date_to
        )

      minutes when is_integer(minutes) ->
        minutes
    end
  end

  defp get_time_range_from_dates(date_from, date_to) do
    with {:ok, from_dt, _} <- DateTime.from_iso8601(date_from),
         {:ok, to_dt, _} <- DateTime.from_iso8601(date_to) do
      DateTime.diff(to_dt, from_dt, :minute)
    else
      _ -> 60
    end
  end

  defp calculate_date_range(socket) do
    case socket.assigns.time_range do
      :custom ->
        parse_custom_dates(
          socket.assigns.date_from,
          socket.assigns.date_to,
          socket.assigns.timezone
        )

      _minutes ->
        {nil, nil}
    end
  end

  defp parse_custom_dates(date_from, date_to, timezone) do
    with {:ok, from_dt, _} <- DateTime.from_iso8601(date_from),
         {:ok, to_dt, _} <- DateTime.from_iso8601(date_to) do
      # Shift to user's timezone if provided
      from_dt =
        if timezone && timezone != "UTC" do
          case DateTime.shift_zone(from_dt, timezone) do
            {:ok, shifted} -> shifted
            _ -> from_dt
          end
        else
          from_dt
        end

      to_dt =
        if timezone && timezone != "UTC" do
          case DateTime.shift_zone(to_dt, timezone) do
            {:ok, shifted} -> shifted
            _ -> to_dt
          end
        else
          to_dt
        end

      {from_dt, to_dt}
    else
      _ -> {nil, nil}
    end
  end

  # Recorded hosts helper functions
  # Normalises a failed `with` step from the four passthrough record/stop-ignoring
  # handlers into a flash event, so each handler keeps a single `{:error, reason}`
  # else clause instead of enumerating step-specific error atoms. `ctx` carries the
  # only wording that varies between handlers: `:entity` ("Host"/"Domain"), `:scope`
  # (:recorded/:ignored, used by the generic fallback) and, for the host
  # stop-ignoring case, `:subject` (the host named in the message).
  defp notify_passthrough_error(socket, :invalid_host, _ctx),
    do: notify_with_event(socket, :error, "Invalid host")

  defp notify_passthrough_error(socket, :no_domain, _ctx),
    do: notify_with_event(socket, :error, "Could not extract domain from host")

  defp notify_passthrough_error(socket, :no_tenant, _ctx),
    do:
      notify_with_event(
        socket,
        :error,
        "No tenant found",
        "No tenant found. Please contact support."
      )

  defp notify_passthrough_error(socket, {:already_in_list, value}, %{entity: entity}),
    do: notify_with_event(socket, :info, "#{entity} #{value} is already in the recorded list")

  defp notify_passthrough_error(socket, :not_in_list, %{entity: "Host", subject: subject}),
    do: notify_with_event(socket, :info, "Host #{subject} is not in the ignored list")

  defp notify_passthrough_error(socket, :not_in_list, %{entity: "Domain"}),
    do: notify_with_event(socket, :info, "Domain is not in the ignored list")

  defp notify_passthrough_error(socket, _reason, %{scope: :recorded}),
    do:
      notify_with_event(
        socket,
        :error,
        "Failed to update recorded hosts",
        "Failed to update recorded hosts. Please try again."
      )

  defp notify_passthrough_error(socket, _reason, %{scope: :ignored}),
    do:
      notify_with_event(
        socket,
        :error,
        "Failed to update ignored hosts",
        "Failed to update ignored hosts. Please try again."
      )

  defp validate_host(nil), do: {:error, :invalid_host}
  defp validate_host(""), do: {:error, :invalid_host}
  defp validate_host(host), do: {:ok, host}

  defp get_current_tenant_id(nil), do: {:error, :no_tenant}
  defp get_current_tenant_id(%{current_tenant_id: nil}), do: {:error, :no_tenant}
  defp get_current_tenant_id(%{current_tenant_id: tenant_id}), do: {:ok, tenant_id}

  defp extract_domain_from_host(nil), do: {:error, :no_domain}
  defp extract_domain_from_host(""), do: {:error, :no_domain}

  defp extract_domain_from_host(host) do
    case Settings.extract_top_domain(host) do
      nil -> {:error, :no_domain}
      domain -> {:ok, domain}
    end
  end

  defp check_host_not_in_recorded_list(host, tenant) do
    current_hosts = tenant.recorded_hosts || []
    if host in current_hosts, do: {:error, {:already_in_list, host}}, else: :ok
  end

  defp check_domain_not_in_recorded_list(domain, tenant) do
    current_hosts = tenant.recorded_hosts || []
    if domain in current_hosts, do: {:error, {:already_in_list, domain}}, else: :ok
  end

  defp add_host_to_recorded_list(tenant, host, current_user) do
    current_hosts = tenant.recorded_hosts || []
    updated_hosts = [host | current_hosts]
    Tenant.update(tenant, %{recorded_hosts: updated_hosts}, actor: current_user)
  end

  defp add_domain_to_recorded_list(tenant, domain, current_user) do
    current_hosts = tenant.recorded_hosts || []
    updated_hosts = [domain | current_hosts]
    Tenant.update(tenant, %{recorded_hosts: updated_hosts}, actor: current_user)
  end

  defp notify_recorded_host_added(socket, host) do
    socket
    |> notify_success("Added #{host} to recorded hosts")
    |> push_event("notification", %{
      type: "success",
      message: "Successfully added #{host} to recorded hosts. This host will now be recorded."
    })
  end

  defp notify_recorded_domain_added(socket, domain) do
    socket
    |> notify_success("Added domain #{domain} to recorded hosts")
    |> push_event("notification", %{
      type: "success",
      message:
        "Successfully added #{domain} to recorded hosts. All subdomains will now be recorded."
    })
  end

  defp notify_with_event(socket, type, message) do
    notify_with_event(socket, type, message, message)
  end

  defp notify_with_event(socket, :error, flash_msg, event_msg) do
    socket
    |> notify_error(flash_msg)
    |> push_event("notification", %{type: "error", message: event_msg})
  end

  defp notify_with_event(socket, :info, flash_msg, event_msg) do
    socket
    |> notify_info(flash_msg)
    |> push_event("notification", %{type: "info", message: event_msg})
  end

  # Stop ignoring helper functions

  defp find_matching_ignored_entry(host, tenant) do
    ignored_hosts = tenant.ignored_hosts || []

    # First try exact match
    if host in ignored_hosts do
      {:ok, host}
    else
      # Try to find a domain pattern that matches
      matching =
        Enum.find(ignored_hosts, fn ignored ->
          # Check if the host ends with the ignored pattern (domain matching)
          String.ends_with?(host, ignored) or
            String.ends_with?(host, "." <> ignored)
        end)

      if matching do
        {:ok, matching}
      else
        {:error, :not_in_list}
      end
    end
  end

  defp find_matching_ignored_domain_entry(domain, tenant) do
    ignored_hosts = tenant.ignored_hosts || []

    # First try exact match
    if domain in ignored_hosts do
      {:ok, domain}
    else
      # Try to find a pattern that matches the domain
      matching =
        Enum.find(ignored_hosts, fn ignored ->
          String.ends_with?(domain, ignored) or
            String.ends_with?(domain, "." <> ignored) or
            ignored == domain
        end)

      if matching do
        {:ok, matching}
      else
        {:error, :not_in_list}
      end
    end
  end

  defp remove_from_ignored_hosts(tenant, entry, current_user) do
    current_hosts = tenant.ignored_hosts || []
    updated_hosts = Enum.reject(current_hosts, &(&1 == entry))
    Tenant.update(tenant, %{ignored_hosts: updated_hosts}, actor: current_user)
  end

  defp notify_stopped_ignoring(socket, entry) do
    socket
    |> notify_success("Removed #{entry} from ignored list")
    |> push_event("notification", %{
      type: "success",
      message: "Successfully removed #{entry} from ignored list. This host will now be recorded."
    })
  end
end
