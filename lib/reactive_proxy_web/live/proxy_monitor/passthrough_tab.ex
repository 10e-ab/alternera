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
  alias ReactiveProxy.HostPattern
  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Proxy.PassthroughStatsCollector
  alias ReactiveProxy.Search.QueryBuilder
  alias ReactiveProxy.Settings
  alias ReactiveProxyWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias ReactiveProxyWeb.ProxyMonitor.Shared.TabVisit

  import ReactiveProxyWeb.Components.PassthroughStatsComponent
  import ReactiveProxyWeb.NotificationHelpers

  require Logger

  @page_size 20

  # URL params carrying the filters, the sort and the page, so a reload or a
  # shared link lands on the same list. Every monitor tab shares one query
  # string and switching tabs keeps all of it, so each key carries a `pt_`
  # prefix: this tab used to write `host`, `protocol` and `reason`, and the
  # HTTP tab reads `protocol` too — its Protocol (Server) filter arrived here
  # as a Type no option matched, a Type set here arrived there, and any
  # filter change here wrote `protocol` back empty, dropping the HTTP tab's
  # filter behind the user's back.
  @host_param "pt_host"
  @type_param "pt_type"
  @reason_param "pt_reason"
  @sort_param "pt_sort"
  @sort_dir_param "pt_sort_dir"
  # Published after every load, which is also where a page past the end has
  # been clamped; page 1 publishes "" (param dropped).
  @page_param "pt_page"

  # The sortable columns (Last Accessed, Host, Connections), by the field the
  # header sends. The default sort stays out of the URL.
  @sort_fields ~w(last_accessed name connection_count)a
  @default_sort_by :connection_count
  @default_sort_order :desc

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
     |> assign(:hosts_sort_by, @default_sort_by)
     |> assign(:hosts_sort_order, @default_sort_order)
     |> assign(:host_filter, "")
     |> assign(:protocol_filter, "")
     |> assign(:reason_filter, "")
     |> assign(:time_range, 60)
     |> assign(:time_anchor, nil)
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

  # The parent sends the shared range with the window the range's ‹ ›
  # stepped to, and a custom range's dates when a step moved them.
  def update(%{set_time_range: :custom} = update, socket) do
    date_from = DatetimeHelpers.sent_or_kept(update[:set_date_from], socket.assigns.date_from)
    date_to = DatetimeHelpers.sent_or_kept(update[:set_date_to], socket.assigns.date_to)

    filter_errors =
      FilterHelpers.validate_date_range_fields(socket.assigns.filter_errors, date_from, date_to)

    socket =
      socket
      |> assign(:time_range, :custom)
      |> assign(:time_anchor, nil)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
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

  # A preset range picked here reaches the parent as a URL change, which sends
  # it back down. Without this clause it fell through to the mount-time
  # `update/2` below, which reads `tenant_id` from the assigns and crashed the
  # whole monitor on a message that carries only the range.
  def update(%{set_time_range: time_range} = update, socket) do
    socket =
      socket
      |> assign(:time_range, time_range)
      |> assign(:time_anchor, update[:set_time_anchor])
      |> assign(:filter_errors, %{})
      |> assign(:hosts_page, 1)
      |> load_passthrough_data()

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
      |> assign(:hosts_sort_by, parse_sort_by(assigns[:initial_sort_by]))
      |> assign(:hosts_sort_order, parse_sort_order(assigns[:initial_sort_order]))
      |> assign(:hosts_page, SafeParams.to_page(assigns[:initial_page]))
      |> assign(:time_range, initial_time_range)
      |> assign(:time_anchor, assigns[:initial_time_anchor])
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

    notify_parent({:url_params_changed, filter_url_params(socket)})

    {:noreply, socket}
  end

  # A sort change sends the list back to page 1; the reload publishes that.
  def handle_event("sort_hosts", %{"field" => field, "direction" => direction}, socket) do
    with {:ok, sort_by} <- validate_sort_by(field),
         {:ok, sort_order} <- validate_sort_order(direction) do
      socket =
        socket
        |> assign(:hosts_sort_by, sort_by)
        |> assign(:hosts_sort_order, sort_order)
        |> assign(:hosts_page, 1)
        |> assign(:hosts_loading, true)
        |> load_hosts_data()

      notify_parent({:url_params_changed, sort_url_params(socket)})

      {:noreply, socket}
    else
      :error ->
        Logger.warning(
          "Ignoring passthrough host sort on #{inspect(field)} #{inspect(direction)}: not a sortable column"
        )

        {:noreply, socket}
    end
  end

  def handle_event("change_hosts_page", %{"page" => page_str}, socket) do
    page = SafeParams.to_page(page_str)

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

  # "" is the option naming an earlier window the range's ‹ › stepped back
  # to: nothing to change.
  def handle_event("change_time_range", %{"time_range" => ""}, socket), do: {:noreply, socket}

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
      |> assign(:time_anchor, nil)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, %{})

    notify_parent(
      {:url_params_changed,
       %{
         "time_range" => "custom",
         "time_at" => "",
         "date_from" => date_from,
         "date_to" => date_to
       }}
    )

    {:noreply, socket}
  end

  def handle_event("change_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = DatetimeHelpers.parse_time_range(time_range_str, 60)

    socket =
      socket
      |> assign(:time_range, time_range)
      |> assign(:time_anchor, nil)
      |> assign(:hosts_page, 1)
      |> assign(:hosts_loading, true)
      |> load_passthrough_data()

    notify_parent({:url_params_changed, %{"time_range" => time_range_str, "time_at" => ""}})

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
         :ok <- check_not_in_recorded_list(host, [host], tenant),
         {:ok, updated_tenant} <- add_to_recorded_list(tenant, [host], current_user) do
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
         entries = Settings.domain_entries(domain),
         :ok <- check_not_in_recorded_list(domain, entries, tenant),
         {:ok, updated_tenant} <- add_to_recorded_list(tenant, entries, current_user) do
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
         {:ok, matching} <- find_matching_ignored_entries(host, tenant),
         {:ok, updated_tenant} <- remove_from_ignored_hosts(tenant, matching, current_user) do
      Settings.update_tenant_settings(tenant.id, updated_tenant)
      {:noreply, notify_stopped_ignoring(socket, matching)}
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
         {:ok, matching} <- find_ignored_domain_entries(domain, tenant),
         {:ok, updated_tenant} <- remove_from_ignored_hosts(tenant, matching, current_user) do
      Settings.update_tenant_settings(tenant.id, updated_tenant)
      {:noreply, notify_stopped_ignoring(socket, matching)}
    else
      {:error, reason} ->
        {:noreply, notify_passthrough_error(socket, reason, %{entity: "Domain", scope: :ignored})}
    end
  end

  # Private functions

  defp do_clear_passthrough_filters(socket) do
    socket =
      socket
      |> assign(:host_filter, "")
      |> assign(:protocol_filter, "")
      |> assign(:reason_filter, "")
      |> assign(:hosts_page, 1)
      |> assign(:hosts_loading, true)
      |> load_hosts_data()

    notify_parent({:url_params_changed, filter_url_params(socket)})

    socket
  end

  # The filters as URL params. The parent merges them into the query string,
  # where an empty value drops the param.
  defp filter_url_params(socket) do
    %{
      @host_param => socket.assigns.host_filter,
      @type_param => socket.assigns.protocol_filter,
      @reason_param => socket.assigns.reason_filter
    }
  end

  defp sort_url_params(socket) do
    case {socket.assigns.hosts_sort_by, socket.assigns.hosts_sort_order} do
      {@default_sort_by, @default_sort_order} ->
        %{@sort_param => "", @sort_dir_param => ""}

      {sort_by, sort_order} ->
        %{@sort_param => Atom.to_string(sort_by), @sort_dir_param => Atom.to_string(sort_order)}
    end
  end

  # The sort from the URL is user input: anything but a sortable column and a
  # direction falls back to the default.
  defp parse_sort_by(value) do
    case validate_sort_by(value) do
      {:ok, sort_by} -> sort_by
      :error -> @default_sort_by
    end
  end

  defp parse_sort_order(value) do
    case validate_sort_order(value) do
      {:ok, sort_order} -> sort_order
      :error -> @default_sort_order
    end
  end

  defp validate_sort_by(value) do
    case Enum.find(@sort_fields, &(Atom.to_string(&1) == value)) do
      nil -> :error
      sort_by -> {:ok, sort_by}
    end
  end

  defp validate_sort_order("asc"), do: {:ok, :asc}
  defp validate_sort_order("desc"), do: {:ok, :desc}
  defp validate_sort_order(_value), do: :error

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

    url_params =
      socket
      |> filter_url_params()
      |> Map.merge(%{"date_from" => date_from, "date_to" => date_to})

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

  # A host update carries ONE event — a tunnel that closed, a fallback, an
  # HTTP passthrough request — not the host's total. It is counted the way
  # `PassthroughStatsCollector` counts it into the rows a reload reads: one
  # connection for a tunnel or a fallback, one request for HTTP passthrough.
  defp build_host_entry(%{host: host, stats_type: type, metrics: metrics, timestamp: timestamp}) do
    {connection_count, request_count} =
      if type == :http_passthrough, do: {0, 1}, else: {1, 0}

    fallback_count = if type == :https_fallback, do: 1, else: 0

    %{
      id: "host-#{host}",
      host: host,
      type: type,
      types: if(type, do: [type], else: []),
      metrics: metrics,
      timestamp: timestamp,
      last_seen: timestamp,
      connection_count: connection_count,
      request_count: request_count,
      bytes_sent: Map.get(metrics, :bytes_sent, 0),
      bytes_received: Map.get(metrics, :bytes_received, 0),
      fallback_count: fallback_count,
      fallback_rate: if(fallback_count > 0, do: 100.0, else: 0.0)
    }
  end

  defp build_host_entry(host_data) do
    # Fallback for already formatted host data
    host_data
  end

  defp handle_host_update(socket, host_update) do
    cond do
      # An earlier window the range's ‹ › stepped back to takes no live
      # hosts: what is happening now is not in it.
      socket.assigns[:time_anchor] ->
        socket

      socket.assigns.paused ->
        assign(socket, :pending_updates, socket.assigns.pending_updates + 1)

      true ->
        live_host_update(socket, host_update)
    end
  end

  defp live_host_update(socket, host_update) do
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
        # The row shows the host's total for the selected range, so the
        # event adds to what the range already held rather than replacing it.
        host_entry =
          add_host_event(socket.assigns.passthrough_hosts_map[host_entry.id], host_entry)

        socket
        |> update(:passthrough_hosts_map, &Map.put(&1, host_entry.id, host_entry))
        |> stream_insert(:passthrough_hosts, host_entry, at: 0, limit: @page_size)
      else
        socket
      end
    else
      # Not on page 1 - just increment the new hosts counter
      update(socket, :new_hosts_count, &(&1 + 1))
    end
  end

  defp add_host_event(nil, event), do: event

  defp add_host_event(existing, event) do
    connection_count = Map.get(existing, :connection_count, 0) + event.connection_count
    request_count = Map.get(existing, :request_count, 0) + event.request_count
    fallback_count = Map.get(existing, :fallback_count, 0) + event.fallback_count
    total = connection_count + request_count

    Map.merge(existing, %{
      types: Enum.uniq(event.types ++ Map.get(existing, :types, [])),
      last_seen: latest(Map.get(existing, :last_seen), event.last_seen),
      connection_count: connection_count,
      request_count: request_count,
      bytes_sent: Map.get(existing, :bytes_sent, 0) + event.bytes_sent,
      bytes_received: Map.get(existing, :bytes_received, 0) + event.bytes_received,
      fallback_count: fallback_count,
      fallback_rate: if(total > 0, do: Float.round(fallback_count / total * 100, 2), else: 0.0)
    })
  end

  defp latest(nil, at), do: at
  defp latest(at, nil), do: at
  defp latest(a, b), do: if(DateTime.compare(a, b) == :gt, do: a, else: b)

  defp host_passes_filters?(host, socket) do
    host_filter = socket.assigns.host_filter
    protocol_filter = socket.assigns.protocol_filter
    reason_filter = socket.assigns.reason_filter

    window_contains_now?(socket) and
      host_matches?(host, host_filter) and
      protocol_matches?(host, protocol_filter) and
      reason_matches?(host, reason_filter)
  end

  # A host entry is an aggregate rather than a recorded row, so there is no
  # timestamp on it to bound the way the other tabs bound an id. What can be
  # said is that a LIVE entry is traffic happening now, so it belongs only
  # while the selected window contains now — a range that has already ended
  # must not keep collecting rows the next reload will not show, and one that
  # has not started yet holds nothing at all.
  #
  # `now` is read BEFORE the window: a relative range ends at the instant it
  # is worked out, so a `now` read after it lay past its end by a few
  # microseconds, and no live host ever joined the default "Last 1 hour". And
  # it is read from the window's own clock, `UUIDv7.now/0`: an OS-clock `now`
  # runs ahead of it while the OS slews a correction the other way, and would
  # land past the window's end just the same.
  defp window_contains_now?(socket) do
    now = UUIDv7.now()

    case effective_date_range(socket) do
      {%DateTime{} = from, %DateTime{} = to} ->
        DateTime.compare(now, from) != :lt and DateTime.compare(now, to) != :gt

      _ ->
        true
    end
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
      {from_date, to_date} = effective_date_range(socket)

      # The summary cards have to cover the SAME window as the host list below
      # them, expressed here as a length ending at the window's upper bound,
      # which is what the collector takes. Otherwise a paused tab shows totals
      # including traffic recorded after the pause while the table underneath
      # stays frozen, and a custom range leaves the cards reading "the last
      # hour" over an unrelated list.
      minutes = max(DateTime.diff(to_date, from_date, :minute), 1)

      stats =
        PassthroughStatsCollector.get_stats_for_time_range(tenant_id, minutes, until: to_date)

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

      last_page = last_page(hosts_data)

      # The page can come from the URL, so it may point past the end once
      # hosts have aged out of the window or a link was shared. Show the last
      # page rather than an empty table.
      if socket.assigns.hosts_page > last_page do
        socket
        |> assign(:hosts_page, last_page)
        |> load_hosts_data()
      else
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
        |> publish_page()
      end
    else
      assign(socket, :hosts_loading, false)
    end
  end

  defp last_page(%{total_count: total_count, per_page: per_page}),
    do: max(ceil(total_count / per_page), 1)

  # The page goes through the parent's plain-merge `{:row_expansion, ...}`
  # handler rather than `{:url_params_changed, ...}`: it only patches when the
  # URL actually changes, and it replaces the history entry, so a refresh
  # tick republishing the same page costs nothing.
  defp publish_page(socket) do
    page = socket.assigns.hosts_page

    send(
      self(),
      {:row_expansion,
       {:expansion_changed, %{@page_param => if(page > 1, do: to_string(page), else: "")}}}
    )

    socket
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

    # Minutes ending now go as minutes, resolved downstream; anything else —
    # a custom range, Today and the other periods, a window the range's ‹ ›
    # stepped to — as the dates it covers.
    case {socket.assigns.time_range, socket.assigns[:time_anchor]} do
      {minutes, nil} when is_integer(minutes) ->
        put_time_range(base_opts, minutes, paused_at)

      _window ->
        {from_date, to_date} = effective_date_range(socket)
        Keyword.merge(base_opts, from_date: from_date, to_date: to_date)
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

  # The window the tab covers, as absolute instants. Both the summary cards
  # and the host list read it, so they cannot describe different ranges. See
  # `DatetimeHelpers.window/6` for what the two local parsers used to get
  # wrong — one of them also shifted a UTC-parsed value INTO the viewer's
  # zone, which moves the instant rather than interpreting it.
  defp effective_date_range(socket) do
    DatetimeHelpers.window(
      socket.assigns.time_range,
      socket.assigns.date_from,
      socket.assigns.date_to,
      socket.assigns[:timezone],
      socket.assigns[:paused_at],
      60,
      socket.assigns[:time_anchor]
    )
  end

  defp notify_passthrough_error(socket, :invalid_host, ctx) do
    Logger.warning("Passthrough #{ctx.scope} update refused: invalid host")
    notify_error(socket, "Invalid host")
  end

  defp notify_passthrough_error(socket, :no_domain, ctx) do
    Logger.warning("Passthrough #{ctx.scope} update refused: could not extract domain")
    notify_error(socket, "Could not extract domain from host")
  end

  defp notify_passthrough_error(socket, :no_tenant, ctx) do
    Logger.error("Passthrough #{ctx.scope} update refused: no tenant assigned to user")
    notify_error(socket, "No tenant found. Please contact support.")
  end

  defp notify_passthrough_error(socket, {:already_in_list, value}, %{entity: entity}),
    do: notify_info(socket, "#{entity} #{value} is already in the recorded list")

  defp notify_passthrough_error(socket, :not_in_list, %{entity: "Host", subject: subject}),
    do: notify_info(socket, "Host #{subject} is not in the passthrough hosts")

  defp notify_passthrough_error(socket, :not_in_list, %{entity: "Domain"}),
    do: notify_info(socket, "Domain is not in the passthrough hosts")

  defp notify_passthrough_error(socket, reason, %{scope: :recorded} = ctx) do
    Logger.error("Failed to update recorded hosts (#{ctx.entity}): #{inspect(reason)}")
    notify_error(socket, "Failed to update recorded hosts. Please try again.")
  end

  defp notify_passthrough_error(socket, reason, %{scope: :ignored} = ctx) do
    Logger.error("Failed to update ignored hosts (#{ctx.entity}): #{inspect(reason)}")
    notify_error(socket, "Failed to update the passthrough hosts. Please try again.")
  end

  # Hosts are stored as the host lists match them: lowercased, no
  # trailing dot (`HostPattern.normalize/1`).
  defp validate_host(host) do
    case HostPattern.normalize(host) do
      nil -> {:error, :invalid_host}
      normalized -> {:ok, normalized}
    end
  end

  defp get_current_tenant_id(nil), do: {:error, :no_tenant}
  defp get_current_tenant_id(%{current_tenant_id: nil}), do: {:error, :no_tenant}
  defp get_current_tenant_id(%{current_tenant_id: tenant_id}), do: {:ok, tenant_id}

  defp extract_domain_from_host(nil), do: {:error, :no_domain}
  defp extract_domain_from_host(""), do: {:error, :no_domain}

  defp extract_domain_from_host(host) do
    case Settings.domain_of_host(host) do
      nil -> {:error, :no_domain}
      domain -> {:ok, domain}
    end
  end

  defp check_not_in_recorded_list(label, entries, tenant) do
    case entries -- (tenant.recorded_hosts || []) do
      [] -> {:error, {:already_in_list, label}}
      _missing -> :ok
    end
  end

  # A domain is recorded through two entries, `x` and `*.x`
  # (`Settings.domain_entries/1`); only the missing ones are added.
  defp add_to_recorded_list(tenant, entries, current_user) do
    current_hosts = tenant.recorded_hosts || []
    updated_hosts = (entries -- current_hosts) ++ current_hosts
    Tenant.update(tenant, %{recorded_hosts: updated_hosts}, actor: current_user)
  end

  defp notify_recorded_host_added(socket, host),
    do: notify_success(socket, "Added #{host} to recorded hosts. This host will now be recorded.")

  defp notify_recorded_domain_added(socket, domain),
    do:
      notify_success(
        socket,
        "Added domain #{domain} to recorded hosts. It and every host below it will now be recorded."
      )

  # Stop ignoring helper functions

  # Every entry that matches the host (its exact entry, any `*.` above
  # it), so the host is really recorded afterwards.
  defp find_matching_ignored_entries(host, tenant) do
    case Settings.entries_matching_host(tenant.ignored_hosts || [], host) do
      [] -> {:error, :not_in_list}
      matching -> {:ok, matching}
    end
  end

  # Both twins of the domain (`x`, `*.x`) and every entry below it.
  defp find_ignored_domain_entries(domain, tenant) do
    case Settings.entries_for_domain(tenant.ignored_hosts || [], domain) do
      [] -> {:error, :not_in_list}
      matching -> {:ok, matching}
    end
  end

  defp remove_from_ignored_hosts(tenant, entries, current_user) do
    current_hosts = tenant.ignored_hosts || []
    updated_hosts = Enum.reject(current_hosts, &(&1 in entries))
    Tenant.update(tenant, %{ignored_hosts: updated_hosts}, actor: current_user)
  end

  defp notify_stopped_ignoring(socket, entries),
    do:
      notify_success(
        socket,
        "Removed #{Enum.join(entries, ", ")} from the passthrough hosts. This host will now be recorded."
      )
end
