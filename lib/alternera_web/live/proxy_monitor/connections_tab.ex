defmodule AlterneraWeb.ProxyMonitor.ConnectionsTab do
  @moduledoc """
  LiveComponent for the Connections tab in the Proxy Monitor.

  Displays inbound and outbound proxy connections with filtering,
  pagination, and real-time updates via StreamBuffer.
  """

  use AlterneraWeb, :live_component
  require Logger

  import Ecto.Query, except: [update: 3]
  import AlterneraWeb.Components.ConnectionComponents

  alias Alternera.Accounts.Client
  alias Alternera.Partition.UUIDv7
  alias Alternera.Repo
  alias Alternera.Search.QueryBuilder
  alias Alternera.SSL.KeyExchange
  alias AlterneraWeb.Components.BlockedAddressNote
  alias AlterneraWeb.Live.Shared.FrozenWindow
  alias AlterneraWeb.ProxyMonitor.PaginationHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  import AlterneraWeb.ProxyMonitor.Shared.FormatHelpers, only: [format_number: 1]
  alias AlterneraWeb.ProxyMonitor.Shared.InitialLoad
  alias AlterneraWeb.ProxyMonitor.Shared.Offline
  alias AlterneraWeb.ProxyMonitor.Shared.RangeLimit
  alias AlterneraWeb.ProxyMonitor.Shared.RowExpansion
  alias AlterneraWeb.ProxyMonitor.Shared.StatsRefresh
  alias AlterneraWeb.ProxyMonitor.Shared.TabVisit

  # URL params carrying this tab's expanded rows (see RowExpansion). Inbound and
  # outbound get one each: they are separate lists, so a single shared param
  # would be pruned down to whichever subtab happens to be on screen and the
  # other side's expansion would be gone by the time the user switched back.
  @expanded_params %{
    "inbound" => "connections_expanded",
    "outbound" => "connections_out_expanded"
  }

  defp expanded_param(subtab), do: Map.fetch!(@expanded_params, subtab)

  # URL param carrying the page, so a reload or a shared link lands on it.
  # Published with the expanded rows after every load, which is also where a
  # page past the end has been clamped; page 1 publishes "" (param dropped).
  #
  # One param for both subtabs, not one each: the page belongs to the list on
  # screen, and switching subtab always starts the other list over on page 1,
  # so a second param would only ever hold a page the UI goes on to discard.
  # A subtab switch reloads, and the reload publishes page 1, dropping it.
  @page_param "conn_page"

  @page_size 20

  # Filters that only exist on one subtab. `conn_filters` is ONE map shared
  # across subtab switches, so a value set on one side persists while its
  # input is hidden on the other — every one-sided filter added to the heex
  # subtab branch and the apply_*_filters pipeline MUST also appear here, or
  # the other subtab's active-filter badge counts a control it doesn't render.
  @inbound_only_filter_keys ["connection_type", "client_id"]
  @outbound_only_filter_keys ["pool_type"]

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:subtab, "inbound")
     |> assign(:conn_page, 1)
     |> assign(:conn_per_page, @page_size)
     |> assign(:conn_paused, false)
     |> assign(:paused_at, nil)
     |> assign(:conn_pending_updates, 0)
     |> assign(:conn_time_range, 60)
     |> assign(:time_anchor, nil)
     |> assign(:conn_custom_range, false)
     |> assign(:conn_filters, default_filters())
     |> assign(:conn_active_filter_count, 0)
     |> assign(:has_next_page, false)
     |> assign(:conn_displayed_count, 0)
     |> assign(:new_conn_count, 0)
     |> assign(:filter_errors, %{})
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     |> assign(:loading, false)
     |> assign(:expanded_rows, MapSet.new())
     # The subtab that is not on screen keeps its own expansion, so switching
     # back and forth does not throw it away.
     |> assign(:expanded_other_subtab, MapSet.new())
     |> assign(:loaded_rows, [])
     |> assign(:stats_collapsed, false)
     |> assign(:conn_stats, default_stats())
     # When the statistics were last read and how long that took, in
     # monotonic ms: what StatsRefresh.due?/3 decides the tick's re-read on.
     |> assign(:conn_stats_read_at, nil)
     |> assign(:conn_stats_read_ms, nil)
     |> assign(:client_options, [])
     |> stream(:connections, [])}
  end

  @impl true
  # The first page, after the connected mount's first render
  # (`Shared.InitialLoad`).
  def update(%{initial_load: true}, socket) do
    case InitialLoad.take(socket) do
      {:load, page, socket} -> {:ok, load_connections(socket, page)}
      {:skip, socket} -> {:ok, socket}
    end
  end

  def update(%{inbound_batch: batch}, socket) do
    socket = process_connection_batch(socket, batch, "inbound")
    {:ok, socket}
  end

  def update(%{outbound_batch: batch}, socket) do
    socket = process_connection_batch(socket, batch, "outbound")
    {:ok, socket}
  end

  def update(%{expand_row: row_id}, socket) do
    expanded_rows = MapSet.put(socket.assigns.expanded_rows, row_id)
    RowExpansion.notify(expanded_param(socket.assigns.subtab), expanded_rows)
    {:ok, assign(socket, :expanded_rows, expanded_rows)}
  end

  def update(%{collapse_row: row_id}, socket) do
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, row_id)
    RowExpansion.notify(expanded_param(socket.assigns.subtab), expanded_rows)
    {:ok, assign(socket, :expanded_rows, expanded_rows)}
  end

  def update(%{clear_filters: true}, socket) do
    {:ok, do_clear_conn_filters(socket)}
  end

  # The parent sends the shared range with the window the range's ‹ ›
  # stepped to, and a custom range's dates when a step moved them.
  def update(%{set_time_range: time_range} = update, socket) when time_range != :custom do
    {:ok,
     socket
     |> assign(:conn_time_range, time_range)
     |> assign(:time_anchor, update[:set_time_anchor])
     |> assign(:conn_custom_range, false)
     |> assign(:filter_errors, %{})
     |> assign(:conn_page, 1)
     |> load_connections()}
  end

  def update(%{set_time_range: :custom} = update, socket) do
    date_from = DatetimeHelpers.sent_or_kept(update[:set_date_from], socket.assigns.date_from)
    date_to = DatetimeHelpers.sent_or_kept(update[:set_date_to], socket.assigns.date_to)

    filter_errors =
      FilterHelpers.validate_date_range_fields(socket.assigns.filter_errors, date_from, date_to)

    socket =
      socket
      |> assign(:conn_time_range, :custom)
      |> assign(:time_anchor, nil)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:conn_custom_range, true)
      |> assign(:filter_errors, filter_errors)
      |> assign(:conn_page, 1)

    socket =
      if map_size(filter_errors) == 0 do
        load_connections(socket)
      else
        socket
      end

    {:ok, socket}
  end

  def update(%{refresh: true} = assigns, socket) do
    # The parent sends the current anchor with the refresh; on resume it is
    # already nil there while this component's own copy still says paused.
    socket = assign(socket, :paused_at, assigns[:paused_at])

    has_expanded = MapSet.size(socket.assigns.expanded_rows) > 0

    if socket.assigns.conn_page == 1 and not has_expanded do
      {:ok, load_connections(socket)}
    else
      {:ok, socket}
    end
  end

  def update(%{stats_tick: now_ms}, socket) do
    {:ok, refresh_connection_stats(socket, now_ms)}
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:current_user, assigns.current_user)
      # A refused address's note shows the allowlist to the operator only.
      |> assign(:operator, BlockedAddressNote.operator?(assigns.current_user))
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:range_limit, assigns[:range_limit] || RangeLimit.default_minutes())
      |> assign(:filters_collapsed, Map.get(assigns, :filters_collapsed, true))
      |> assign(:stats_collapsed, assigns[:stats_collapsed] || false)
      |> assign(:conn_paused, assigns[:initial_paused] || false)
      |> assign(:paused_at, assigns[:paused_at])
      |> assign(:conn_pending_updates, assigns[:pending_updates] || 0)
      |> maybe_initialize(assigns)
      |> maybe_apply_cross_tab_filter(assigns)

    {:ok, socket}
  end

  defp maybe_initialize(socket, assigns) do
    socket = TabVisit.reset_on_revisit(socket, assigns)

    if socket.assigns.initialized do
      socket
    else
      do_initialize(socket, assigns)
    end
  end

  defp do_initialize(socket, assigns) do
    initial_params = extract_initial_params(assigns)
    filters = build_initial_filters(assigns, initial_params.connection_id)
    timezone = assigns[:timezone] || "UTC"

    {date_from, date_to} =
      if initial_params.time_range == :custom do
        RangeLimit.default_dates(
          initial_params.date_from,
          initial_params.date_to,
          assigns[:range_limit],
          timezone,
          assigns[:paused_at]
        )
      else
        {initial_params.date_from, initial_params.date_to}
      end

    initial_filter_errors =
      if initial_params.time_range == :custom do
        FilterHelpers.validate_date_range_fields(%{}, date_from, date_to)
      else
        %{}
      end

    socket =
      socket
      |> assign(:initialized, true)
      # Restore expansion from the URL on first init only; from then on the
      # local sets are authoritative and push changes back to the URL. Both
      # subtabs are restored, so the one that is not showing keeps its rows.
      |> assign(
        :expanded_rows,
        RowExpansion.parse(expanded_param_value(assigns, initial_params.subtab))
      )
      |> assign(
        :expanded_other_subtab,
        RowExpansion.parse(expanded_param_value(assigns, other_subtab(initial_params.subtab)))
      )
      |> assign(
        :client_options,
        load_client_options(socket.assigns.tenant_id, socket.assigns.current_user)
      )
      |> assign(:subtab, initial_params.subtab)
      |> assign(:conn_time_range, initial_params.time_range)
      |> assign(:time_anchor, assigns[:initial_time_anchor])
      |> assign(:conn_custom_range, initial_params.time_range == :custom)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:conn_filters, filters)
      |> assign(:conn_active_filter_count, count_active_filters(filters, initial_params.subtab))
      |> assign(:filter_errors, initial_filter_errors)

    if map_size(initial_filter_errors) == 0 do
      InitialLoad.start(socket, SafeParams.to_page(assigns[:initial_page]))
    else
      socket
    end
  end

  defp extract_initial_params(assigns) do
    %{
      time_range: assigns[:initial_time_range] || 60,
      date_from: assigns[:initial_date_from] || "",
      date_to: assigns[:initial_date_to] || "",
      connection_id: assigns[:initial_connection_id] || "",
      subtab: assigns[:initial_subtab] || "inbound"
    }
  end

  defp build_initial_filters(assigns, connection_id) do
    %{
      "host" => assigns[:host] || "",
      "connection_type" => assigns[:conn_type] || "",
      "pool_type" => assigns[:pool_type] || "",
      "status" => assigns[:status] || "",
      "close_reason" => assigns[:close_reason] || "",
      "key_exchange" => sanitize_key_exchange_param(assigns[:key_exchange]),
      "connection_id" => connection_id,
      "client_id" => sanitize_client_param(assigns[:client])
    }
  end

  # The form select only emits DB-sourced UUIDs, so a non-UUID value can only
  # arrive via a hand-edited/truncated URL. Drop it HERE (with a log) instead
  # of at query time, so the active-filter badge and the query always agree —
  # silently ignoring it at query time would show "1 active filter" over
  # unfiltered results.
  defp sanitize_client_param(value) when is_binary(value) and value != "" do
    case QueryBuilder.validate_uuid_filter(value) do
      :ok ->
        value

      {:error, _} ->
        Logger.warning("Ignoring invalid client URL filter param: #{inspect(value)}")
        ""
    end
  end

  defp sanitize_client_param(_), do: ""

  @key_exchange_values ~w(post_quantum classical tls12 none)

  # Only the select's values: anything else in a hand-edited URL is dropped
  # here, with a log, so the badge and the query agree.
  defp sanitize_key_exchange_param(value) when value in @key_exchange_values, do: value
  defp sanitize_key_exchange_param(value) when value in [nil, ""], do: ""

  defp sanitize_key_exchange_param(value) do
    Logger.warning("Ignoring invalid key_exchange URL param: #{inspect(value)}")
    ""
  end

  # Apply cross-tab filter when already initialized and connection_id or subtab changes via URL
  defp maybe_apply_cross_tab_filter(socket, assigns) do
    if socket.assigns.initialized do
      new_connection_id = assigns[:initial_connection_id] || ""
      current_connection_id = socket.assigns.conn_filters["connection_id"] || ""
      new_subtab = assigns[:initial_subtab]
      subtab_changed = new_subtab && new_subtab != socket.assigns.subtab

      socket =
        if subtab_changed do
          put_subtab(socket, new_subtab)
        else
          socket
        end

      connection_id_changed =
        new_connection_id != "" and new_connection_id != current_connection_id

      if connection_id_changed do
        filters = Map.put(socket.assigns.conn_filters, "connection_id", new_connection_id)

        socket
        |> assign(:conn_filters, filters)
        |> assign(:conn_active_filter_count, count_active_filters(filters, socket.assigns.subtab))
        |> assign(:conn_page, 1)
        |> load_connections()
      else
        if subtab_changed do
          socket
          |> assign(:conn_page, 1)
          |> assign(:new_conn_count, 0)
          |> load_connections()
        else
          socket
        end
      end
    else
      socket
    end
  end

  # --- Event handlers ---

  @impl true
  # Server-driven row expansion. Stream rows do not re-render when an assign
  # changes, so the row has to be re-inserted on both expand and collapse for
  # the details panel to appear or disappear.
  def handle_event("toggle_expand", %{"id" => row_id}, socket) do
    if Offline.away?() and
         not Enum.any?(socket.assigns.loaded_rows, &(to_string(&1.id) == row_id)) do
      {:noreply, Offline.refuse_details(socket, row_id)}
    else
      toggle_expand(row_id, socket)
    end
  end

  def handle_event("switch_subtab", %{"subtab" => subtab}, socket)
      when subtab in ["inbound", "outbound"] do
    socket =
      socket
      |> put_subtab(subtab)
      |> assign(
        :conn_active_filter_count,
        count_active_filters(socket.assigns.conn_filters, subtab)
      )
      |> assign(:conn_page, 1)
      |> assign(:new_conn_count, 0)
      |> load_connections()

    notify_parent({:url_params_changed, %{"connection_subtab" => subtab}})

    {:noreply, socket}
  end

  def handle_event("toggle_filters", _params, socket) do
    notify_parent({:toggle_filters, nil})
    {:noreply, socket}
  end

  def handle_event("toggle_conn_pause", _params, socket) do
    new_paused = !socket.assigns.conn_paused

    socket =
      if new_paused do
        assign(socket, :conn_paused, true)
      else
        socket
        |> assign(:conn_paused, false)
        |> assign(:conn_pending_updates, 0)
        |> load_connections()
      end

    send(self(), {:connections_pause_changed, new_paused})

    {:noreply, socket}
  end

  def handle_event("conn_page_change", %{"page" => page_str}, socket) do
    page = SafeParams.to_page(page_str)
    {connections, has_next_page} = load_connection_list(socket, page: page)

    socket =
      socket
      |> assign(:conn_page, page)
      |> assign(:has_next_page, has_next_page)
      |> stream(:connections, connections, reset: true)
      |> assign(:conn_displayed_count, length(connections))
      |> sync_expanded_rows(connections)
      |> then(fn s ->
        if page == 1, do: assign(s, :new_conn_count, 0), else: s
      end)

    {:noreply, socket}
  end

  def handle_event("refresh", _params, socket) do
    socket =
      socket
      |> assign(:conn_page, 1)
      |> load_connections()

    {:noreply, socket}
  end

  # "" is the option naming an earlier window the range's ‹ › stepped back
  # to: nothing to change.
  def handle_event("change_conn_time_range", %{"time_range" => ""}, socket),
    do: {:noreply, socket}

  def handle_event("change_conn_time_range", %{"time_range" => "custom"}, socket) do
    timezone = socket.assigns.timezone

    {date_from, date_to} =
      FilterHelpers.default_custom_date_range(
        socket.assigns.date_from,
        socket.assigns.date_to,
        timezone
      )

    socket =
      socket
      |> assign(:conn_time_range, :custom)
      |> assign(:time_anchor, nil)
      |> assign(:conn_custom_range, true)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, %{})
      |> load_connections()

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

  def handle_event("change_conn_time_range", %{"time_range" => time_range_str}, socket) do
    filters = socket.assigns.conn_filters

    socket =
      socket
      |> assign(:conn_time_range, DatetimeHelpers.parse_time_range(time_range_str, 60))
      |> assign(:time_anchor, nil)

    # As a window rather than minutes, so Today, This week and This month
    # load as the ranges they are.
    time_range = get_effective_time_range(socket)
    {connections, has_next_page} = load_connection_list(socket, time_range: time_range, page: 1)

    socket =
      socket
      |> assign(:conn_custom_range, false)
      |> assign(:filter_errors, %{})
      |> assign(:conn_page, 1)
      |> assign(:has_next_page, has_next_page)
      |> read_connection_stats(time_range, filters)
      |> stream(:connections, connections, reset: true)
      |> assign(:conn_displayed_count, length(connections))
      |> sync_expanded_rows(connections)

    notify_parent({:url_params_changed, %{"time_range" => time_range_str, "time_at" => ""}})

    {:noreply, socket}
  end

  def handle_event("change_conn_date_range", %{"conn_date_from" => date_from}, socket) do
    handle_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_conn_date_range", %{"conn_date_to" => date_to}, socket) do
    handle_date_range_change(socket, socket.assigns.date_from, date_to)
  end

  def handle_event("update_conn_filters", %{"conn_filters" => incoming_filters}, socket) do
    # Merge with existing filters to preserve values from the other subtab's hidden inputs
    filters = Map.merge(socket.assigns.conn_filters, incoming_filters)
    active_count = count_active_filters(filters, socket.assigns.subtab)

    filter_errors =
      validate_conn_filters(filters)
      |> then(fn errors ->
        if socket.assigns.conn_time_range == :custom do
          FilterHelpers.validate_date_range_fields(
            errors,
            socket.assigns.date_from,
            socket.assigns.date_to
          )
        else
          errors
        end
      end)

    socket =
      socket
      |> assign(:conn_filters, filters)
      |> assign(:conn_active_filter_count, active_count)
      |> assign(:filter_errors, filter_errors)

    socket =
      if map_size(filter_errors) == 0 do
        time_range = get_effective_time_range(socket)

        {connections, has_next_page} =
          load_connection_list(socket, time_range: time_range, filters: filters, page: 1)

        socket
        |> assign(:conn_page, 1)
        |> assign(:has_next_page, has_next_page)
        |> read_connection_stats(time_range, filters)
        |> stream(:connections, connections, reset: true)
        |> assign(:conn_displayed_count, length(connections))
        |> sync_expanded_rows(connections)
      else
        socket
      end

    notify_parent({:url_params_changed, conn_filters_to_url_params(filters)})

    {:noreply, socket}
  end

  # Navigate to a traffic tab filtered by this connection's traffic
  def handle_event("show_traffic", %{"connection-id" => conn_id} = params, socket) do
    target_tab = Map.get(params, "tab", "http")

    monitor_tab =
      case target_tab do
        "websocket" -> "websocket"
        "ssl_errors" -> "ssl_errors"
        _ -> "http"
      end

    # HTTP tab uses a merged connection_id field (matches both inbound and outbound)
    # WebSocket and SSL Error tabs still use inbound_connection_id
    filter_key =
      case monitor_tab do
        "http" -> "connection_id"
        _ -> "inbound_connection_id"
      end

    filter_params =
      %{
        "monitor_tab" => monitor_tab,
        filter_key => conn_id
      }
      |> put_time_range_params(socket)

    notify_parent({:url_params_changed, filter_params})
    {:noreply, socket}
  end

  def handle_event("clear_conn_filters", _params, socket) do
    {:noreply, do_clear_conn_filters(socket)}
  end

  defp validate_conn_filters(filters) do
    %{}
    |> validate_conn_id_field(:connection_id, filters["connection_id"])
  end

  defp validate_conn_id_field(errors, _key, value) when value in [nil, ""], do: errors

  defp validate_conn_id_field(errors, key, value) do
    value = String.trim(value)

    # Accept the numeric Connection ID shown in the details panel (inbound)
    # or the row UUID (inbound + outbound).
    cond do
      value =~ ~r/^\d+$/ -> errors
      QueryBuilder.validate_uuid_filter(value) == :ok -> errors
      true -> Map.put(errors, key, "Must be a numeric connection ID or a UUID")
    end
  end

  defp do_clear_conn_filters(socket) do
    filters = default_filters()
    time_range = get_effective_time_range(socket)

    {connections, has_next_page} =
      load_connection_list(socket, time_range: time_range, filters: filters, page: 1)

    notify_parent({:url_params_changed, conn_filters_to_url_params(filters)})

    socket
    |> assign(:conn_filters, filters)
    |> assign(:conn_active_filter_count, 0)
    |> assign(:filter_errors, %{})
    |> assign(:conn_page, 1)
    |> assign(:has_next_page, has_next_page)
    |> read_connection_stats(time_range, filters)
    |> stream(:connections, connections, reset: true)
    |> assign(:conn_displayed_count, length(connections))
    |> sync_expanded_rows(connections)
  end

  # --- Private functions ---

  # Options for the inbound "Client" filter select: the tenant's
  # clients, including inactive ones — historical connections keep referencing
  # a user after it's deactivated, and the filter must still find them.
  #
  # Read through the Ash resource so Client's read policy applies (roster
  # visible to tenant_admin/developer only) — a raw clients query here
  # bypassed the policy the rest of the monitor deliberately honors
  # (see http_tab.ex load_client_cached/3).
  # A row's client name comes from the options above, which Client's
  # read policy decided, never from the row: the rows are raw queries (and
  # live broadcasts that carry the name), and a join on clients showed
  # the roster to a log_viewer the policy keeps it from. A viewer without the
  # roster sees the id.
  defp name_client(%{client_id: id} = row, socket) when is_binary(id) do
    name = Enum.find_value(socket.assigns.client_options, fn {n, uid} -> uid == id && n end)
    Map.put(row, :client_display_name, name)
  end

  defp name_client(row, _socket), do: Map.delete(row, :client_display_name)

  defp toggle_expand(row_id, socket) do
    expanded_rows = socket.assigns.expanded_rows

    expanded_rows =
      if MapSet.member?(expanded_rows, row_id) do
        MapSet.delete(expanded_rows, row_id)
      else
        MapSet.put(expanded_rows, row_id)
      end

    RowExpansion.notify(expanded_param(socket.assigns.subtab), expanded_rows)

    socket =
      case Enum.find(socket.assigns.loaded_rows, &(to_string(&1.id) == row_id)) do
        nil ->
          # Live-inserted rows never enter loaded_rows — fall back to the DB
          # so the toggle still re-renders the row (panel visibility is
          # server-rendered inline style).
          case fetch_connection_by_id(socket.assigns.subtab, row_id, socket.assigns.tenant_id) do
            nil ->
              Logger.warning("[Connections] Connection #{row_id} not found for expansion toggle")

              socket

            conn ->
              stream_insert(socket, :connections, name_client(conn, socket))
          end

        row ->
          stream_insert(socket, :connections, row)
      end

    {:noreply, assign(socket, :expanded_rows, expanded_rows)}
  end

  defp load_client_options(nil, _current_user), do: []
  defp load_client_options(_tenant_id, nil), do: []

  defp load_client_options(tenant_id, current_user) do
    if Offline.away?(), do: [], else: read_client_options(tenant_id, current_user)
  end

  defp read_client_options(tenant_id, current_user) do
    case Client.read(actor: current_user, tenant: tenant_id) do
      {:ok, users} ->
        users
        |> Enum.sort_by(& &1.display_name)
        |> Enum.map(&{&1.display_name, &1.id})

      {:error, error} ->
        Logger.error("Failed to load client filter options: #{inspect(error)}")
        []
    end
  end

  defp default_filters do
    %{
      "host" => "",
      "connection_type" => "",
      "pool_type" => "",
      "status" => "",
      "close_reason" => "",
      "key_exchange" => "",
      "connection_id" => "",
      "client_id" => ""
    }
  end

  @list %{
    stream: :connections,
    page: :conn_page,
    empty: [conn_displayed_count: 0, loaded_rows: [], expanded_rows: MapSet.new()]
  }

  # Every reload starts over on page 1 but the first, which lands on the page
  # the URL names. That page may point past the end once connections have aged
  # out of the window or a link was shared. The list has no total count, so
  # only an empty page past the first pays for one, to find the last page and
  # show it rather than an empty table.
  defp load_connections(socket, page \\ 1) do
    # This read answers the tab, so a first read still due is not needed.
    socket = InitialLoad.forget(socket)
    filters = {socket.assigns.subtab, socket.assigns.conn_filters}
    Offline.load(socket, @list, filters, page, &read_connections(&1, page))
  end

  defp read_connections(socket, page) do
    socket = assign(socket, :loading, true)
    time_range = get_effective_time_range(socket)
    filters = socket.assigns.conn_filters

    {connections, has_next_page} =
      load_connection_list(socket, time_range: time_range, filters: filters, page: page)

    last_page =
      if connections == [] and page > 1 do
        last_page(socket, time_range, filters)
      end

    if last_page && last_page < page do
      load_connections(socket, last_page)
    else
      finish_load(socket, connections, has_next_page, page)
    end
  end

  defp finish_load(socket, connections, has_next_page, page) do
    socket
    |> assign(:loading, false)
    |> assign(:has_next_page, has_next_page)
    |> assign(:conn_page, page)
    |> read_connection_stats()
    |> stream(:connections, connections, reset: true)
    |> assign(:conn_displayed_count, length(connections))
    |> sync_expanded_rows(connections)
  end

  # Keeps the expanded set (and the URL) to rows actually on this page, so a
  # filter change or page turn cannot leave stale ids behind. Only the subtab on
  # screen is pruned — the other one's rows were never loaded, so pruning
  # against this list would wipe state the user still expects to find there.
  #
  # The page is also kept in an assign: connections are read as plain maps via
  # Ecto (not Ash resources), and toggling expansion has to re-insert the row
  # into the stream, which is cheaper from the page already in memory than from
  # a fresh single-row query.
  #
  # Both expanded sets and the page travel in one message, through the parent's
  # plain-merge handler.
  defp sync_expanded_rows(socket, rows) do
    subtab = socket.assigns.subtab
    expanded = RowExpansion.prune(socket.assigns.expanded_rows, Enum.map(rows, & &1.id))
    page = socket.assigns.conn_page

    send(
      self(),
      {:row_expansion,
       {:expansion_changed,
        %{
          expanded_param(subtab) => RowExpansion.to_param(expanded),
          expanded_param(other_subtab(subtab)) =>
            RowExpansion.to_param(socket.assigns.expanded_other_subtab),
          @page_param => if(page > 1, do: to_string(page), else: "")
        }}}
    )

    socket
    |> assign(:expanded_rows, expanded)
    |> assign(:loaded_rows, rows)
  end

  # The ONLY place :subtab changes after mount. Each subtab owns its expanded
  # rows, so the two sets have to travel with it: loading a subtab prunes the
  # active set against the rows it just fetched, and a set left pointing at the
  # wrong subtab would be pruned to nothing. Both the user's click and the
  # URL-driven switch (a patch can arrive carrying the previous subtab) go
  # through here for that reason.
  defp put_subtab(socket, subtab) do
    if subtab == socket.assigns.subtab do
      socket
    else
      socket
      |> assign(:expanded_rows, socket.assigns.expanded_other_subtab)
      |> assign(:expanded_other_subtab, socket.assigns.expanded_rows)
      |> assign(:subtab, subtab)
    end
  end

  defp other_subtab("inbound"), do: "outbound"
  defp other_subtab(_subtab), do: "inbound"

  defp expanded_param_value(assigns, "inbound"), do: assigns[:initial_expanded]
  defp expanded_param_value(assigns, _outbound), do: assigns[:initial_expanded_outbound]

  # The last page holding a connection under the current filters and window,
  # or nil when the count fails (the page is then left as it is).
  defp last_page(socket, time_range, filters) do
    {table, base_fn, filter_fn} = subtab_query_parts(socket.assigns.subtab)

    count =
      table
      |> base_fn.(socket.assigns.tenant_id, time_range, socket.assigns[:paused_at])
      |> filter_fn.(filters)
      |> select([c], count(c.id))
      |> Repo.one()

    max(ceil(count / socket.assigns.conn_per_page), 1)
  rescue
    error ->
      Logger.error("Failed to count connections for the last page: #{inspect(error)}")
      nil
  end

  defp load_connection_list(socket, opts) do
    time_range = Keyword.get(opts, :time_range, get_effective_time_range(socket))
    filters = Keyword.get(opts, :filters, socket.assigns.conn_filters)
    page = Keyword.get(opts, :page, socket.assigns.conn_page)
    per_page = socket.assigns.conn_per_page
    offset = (page - 1) * per_page

    all_results =
      query_connections(socket.assigns.subtab, socket.assigns.tenant_id, time_range, filters,
        limit: per_page + 1,
        offset: offset,
        paused_at: socket.assigns[:paused_at]
      )

    {connections, has_next_page} = PaginationHelpers.sentinel_pagination(all_results, per_page)
    {Enum.map(connections, &name_client(&1, socket)), has_next_page}
  end

  # Either a lookback in minutes or an absolute `{from, to}` window. A custom
  # range is absolute: collapsing it to its LENGTH would silently re-anchor it
  # at "now", so picking 01:00-06:30 this afternoon would show the last five
  # and a half hours instead of that morning.
  #
  # The parse itself lives in `DatetimeHelpers.window/6`, which every monitor
  # tab now shares — four of them used to work it out separately and three got
  # it wrong the same way.
  defp get_effective_time_range(socket) do
    limit = socket.assigns.range_limit
    range = RangeLimit.range(socket.assigns.conn_time_range, limit)

    range
    |> DatetimeHelpers.window(
      socket.assigns.date_from,
      socket.assigns.date_to,
      socket.assigns[:timezone],
      socket.assigns[:paused_at],
      60,
      socket.assigns[:time_anchor]
    )
    |> RangeLimit.window(range, limit, socket.assigns[:timezone], socket.assigns[:paused_at])
  end

  defp handle_date_range_change(socket, date_from, date_to) do
    # The URL is sent the dates as they were picked, so the page can say that
    # it shortened them; the tab shows and reads the shortened ones.
    {picked_from, picked_to} = {date_from, date_to}

    {date_from, date_to} =
      RangeLimit.dates(
        date_from,
        date_to,
        socket.assigns.range_limit,
        socket.assigns.timezone,
        socket.assigns[:paused_at]
      )

    filter_errors =
      FilterHelpers.validate_date_range_fields(socket.assigns.filter_errors, date_from, date_to)

    socket =
      socket
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)

    if map_size(filter_errors) == 0 do
      socket = load_connections(socket)

      url_params =
        socket.assigns.conn_filters
        |> conn_filters_to_url_params()
        |> Map.merge(%{"date_from" => picked_from, "date_to" => picked_to})

      notify_parent({:url_params_changed, url_params})
      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  defp process_connection_batch(socket, batch, source_subtab) do
    # Only process if the batch matches the currently viewed subtab
    if socket.assigns.subtab != source_subtab do
      socket
    else
      Enum.reduce(batch.messages, socket, fn message, acc_socket ->
        case message do
          {event, conn_data} when event in [:inbound_open, :outbound_open] ->
            handle_new_connection(acc_socket, conn_data)

          {event, close_data} when event in [:inbound_close, :outbound_close] ->
            handle_connection_close(acc_socket, close_data)

          _ ->
            acc_socket
        end
      end)
    end
  end

  defp handle_new_connection(socket, conn_data) do
    if socket.assigns.conn_paused do
      assign(socket, :conn_pending_updates, socket.assigns.conn_pending_updates + 1)
    else
      if connection_passes_filters?(
           conn_data,
           socket.assigns.subtab,
           socket.assigns.conn_filters,
           get_effective_time_range(socket)
         ) do
        if socket.assigns.conn_page == 1 do
          socket
          |> stream_insert(:connections, name_client(conn_data, socket),
            at: 0,
            limit: @page_size
          )
          |> update(:conn_displayed_count, &min(&1 + 1, @page_size))
        else
          update(socket, :new_conn_count, &(&1 + 1))
        end
      else
        socket
      end
    end
  end

  defp handle_connection_close(socket, %{id: id} = close) do
    case fetch_connection_by_id(socket.assigns.subtab, id, socket.assigns.tenant_id) do
      # The database refused the row, so the one on screen from the open event
      # is no recorded connection, and a reload would not show it.
      nil ->
        stream_delete_by_dom_id(socket, :connections, "connections-#{id}")

      conn ->
        conn = conn |> with_close(close) |> name_client(socket)

        # Gate on the IMMUTABLE filters only: a row that never matched the
        # filtered view must not be inserted by its close event, but status
        # is deliberately not checked — a displayed row must still receive
        # its close update even while filtering "active".
        if connection_passes_immutable_filters?(
             conn,
             socket.assigns.subtab,
             socket.assigns.conn_filters,
             get_effective_time_range(socket)
           ) do
          stream_insert(socket, :connections, conn)
        else
          socket
        end
    end
  rescue
    error ->
      Logger.error("Failed to handle connection close for #{id}: #{inspect(error)}")
      socket
  end

  # A row the database refused the close of still reads as open; the event
  # knows better.
  defp with_close(%{disconnected_at: nil} = conn, close) do
    told = close |> Map.take(Map.keys(conn)) |> Map.reject(fn {_field, v} -> is_nil(v) end)
    Map.merge(conn, told)
  end

  defp with_close(conn, _close), do: conn

  defp connection_passes_filters?(conn, subtab, filters, window) do
    connection_passes_immutable_filters?(conn, subtab, filters, window) and
      status_match?(conn, filters["status"])
  end

  # The filters whose answer can never change over a connection's lifetime
  # (unlike status). Used both for live-open inserts and close updates.
  defp connection_passes_immutable_filters?(conn, subtab, filters, window) do
    # connection_type / client apply to inbound only, pool_type to outbound
    subtab_ok =
      case subtab do
        "inbound" ->
          type_match?(conn, filters["connection_type"]) and
            client_match?(conn, filters["client_id"])

        "outbound" ->
          pool_type_match?(conn, filters["pool_type"])
      end

    subtab_ok and
      within_window?(conn, window) and
      host_match?(conn, subtab, filters["host"]) and
      close_reason_match?(conn, filters["close_reason"]) and
      key_exchange_match?(conn, filters["key_exchange"]) and
      connection_id_match?(conn, filters["connection_id"])
  end

  # Mirrors `base_connection_query/4`, including its lower bound being an OR:
  # the window selects connections that were ALIVE during it, not ones opened
  # in it, because a pooled or tunnelled connection routinely outlives the
  # range and its id records only when it was accepted. The upper bound is a
  # plain id ceiling, and it is the half that matters for a live row — a
  # custom range that has already ended must not keep filling with rows the
  # next reload drops.
  defp within_window?(conn, {from_date, to_date}) do
    id = conn |> Map.get(:id) |> to_string() |> String.downcase()
    disconnected_at = Map.get(conn, :disconnected_at)

    above_floor? =
      case from_date do
        %DateTime{} = from ->
          id >= UUIDv7.from_datetime(from) or is_nil(disconnected_at) or
            not before?(disconnected_at, from)

        _ ->
          true
      end

    below_ceiling? =
      case to_date do
        %DateTime{} = to -> id <= UUIDv7.upper_bound(to)
        _ -> true
      end

    above_floor? and below_ceiling?
  end

  # `disconnected_at` is a naive datetime on the row and a DateTime on a
  # broadcast, and the query compares it against a naive bound.
  defp before?(%DateTime{} = value, %DateTime{} = bound), do: DateTime.before?(value, bound)

  defp before?(%NaiveDateTime{} = value, %DateTime{} = bound) do
    NaiveDateTime.before?(value, DateTime.to_naive(bound))
  end

  defp before?(_value, _bound), do: false

  defp close_reason_match?(_conn, nil), do: true
  defp close_reason_match?(_conn, ""), do: true

  # Mirrors `maybe_filter_close_reason/2`. An OPEN connection has no reason
  # yet, so it cannot match one — `ilike(NULL, ...)` is NULL in the query, and
  # "" contains no term here. That is why this belongs with the filters that
  # gate the close update too: by then the reason is known and decides.
  defp close_reason_match?(conn, pattern) do
    value = String.downcase(Map.get(conn, :close_reason) || "")

    QueryBuilder.parse_or_terms(pattern)
    |> Enum.any?(fn term -> String.contains?(value, String.downcase(term)) end)
  end

  defp type_match?(_conn, nil), do: true
  defp type_match?(_conn, ""), do: true

  defp type_match?(conn, "all_http") do
    Map.get(conn, :connection_type) in ["http", "https", "http2"]
  end

  defp type_match?(conn, type) do
    Map.get(conn, :connection_type) == type
  end

  # Mirrors maybe_filter_key_exchange/2 for a live row.
  defp key_exchange_match?(_conn, value) when value in [nil, ""], do: true

  defp key_exchange_match?(conn, value) do
    kind = KeyExchange.kind(Map.get(conn, :tls_version), Map.get(conn, :key_exchange))

    case value do
      "post_quantum" -> kind == :post_quantum
      # Every connection whose pill reads Classical, TLS 1.2 included.
      "classical" -> kind in [:classical, :tls12]
      "tls12" -> kind == :tls12
      "none" -> Map.get(conn, :tls_version) in [nil, ""]
      _ -> true
    end
  end

  defp pool_type_match?(_conn, nil), do: true
  defp pool_type_match?(_conn, ""), do: true

  defp pool_type_match?(conn, type) do
    Map.get(conn, :pool_type) == type
  end

  defp client_match?(_conn, nil), do: true
  defp client_match?(_conn, ""), do: true

  defp client_match?(conn, client_id) do
    Map.get(conn, :client_id) == client_id
  end

  defp host_match?(_conn, _subtab, nil), do: true
  defp host_match?(_conn, _subtab, ""), do: true

  defp host_match?(conn, subtab, pattern) do
    host =
      case subtab do
        "inbound" -> Map.get(conn, :target_host) || ""
        "outbound" -> Map.get(conn, :host) || ""
      end

    host_lower = String.downcase(host)

    QueryBuilder.parse_or_terms(pattern)
    |> Enum.any?(fn term -> String.contains?(host_lower, String.downcase(term)) end)
  end

  defp status_match?(_conn, nil), do: true
  defp status_match?(_conn, ""), do: true

  defp status_match?(conn, "active"), do: is_nil(Map.get(conn, :disconnected_at))
  defp status_match?(conn, "closed"), do: not is_nil(Map.get(conn, :disconnected_at))
  defp status_match?(_conn, _), do: true

  defp connection_id_match?(_conn, nil), do: true
  defp connection_id_match?(_conn, ""), do: true

  defp connection_id_match?(conn, id) do
    # Mirror maybe_filter_connection_id/3: the filter accepts either the row
    # UUID or the numeric per-connection id (the value the details panel
    # shows), so live events must match on both or a numeric filter would
    # silently drop every open/close update for the row it displays.
    id = String.trim(id)
    Map.get(conn, :id) == id or Map.get(conn, :connection_id) == id
  end

  # Tenant-scoped: the id may come straight from a client event
  # (phx-value-id), so the tenant filter is the authorization boundary.
  defp fetch_connection_by_id("inbound", id, tenant_id) do
    from(c in "inbound_connections",
      where: c.id == type(^id, :binary_id) and c.tenant_id == type(^tenant_id, :binary_id),
      select: %{
        id: type(c.id, :string),
        connection_id: c.connection_id,
        connection_type: c.connection_type,
        client_ip: c.client_ip,
        client_port: c.client_port,
        target_host: c.target_host,
        target_port: c.target_port,
        tls_version: c.tls_version,
        cipher_suite: c.cipher_suite,
        alpn_protocol: c.alpn_protocol,
        sni_hostname: c.sni_hostname,
        proxy_cert_fingerprint: c.proxy_cert_fingerprint,
        proxy_cert_subject: c.proxy_cert_subject,
        proxy_cert_valid_until: c.proxy_cert_valid_until,
        instance_id: c.instance_id,
        server_cert_fingerprint: c.server_cert_fingerprint,
        server_cert_subject: c.server_cert_subject,
        server_cert_issuer: c.server_cert_issuer,
        handshake_duration_us: c.handshake_duration_us,
        tls_session_resumed: c.tls_session_resumed,
        key_exchange: c.key_exchange,
        key_exchange_would_refuse: c.key_exchange_would_refuse,
        client_offered_post_quantum: c.client_offered_post_quantum,
        connected_at: c.connected_at,
        disconnected_at: c.disconnected_at,
        close_reason: c.close_reason,
        auth_method: c.auth_method,
        client_id: type(c.client_id, :string),
        total_request_count: c.total_request_count,
        bytes_sent: c.bytes_sent,
        bytes_received: c.bytes_received,
        streams_refused_count: c.streams_refused_count,
        streams_refused_reasons: c.streams_refused_reasons,
        local_ip: c.local_ip,
        local_port: c.local_port,
        time_to_first_request_ms: c.time_to_first_request_ms,
        idle_ms_at_close: c.idle_ms_at_close,
        client_max_concurrent_streams: c.client_max_concurrent_streams,
        client_initial_window_size: c.client_initial_window_size,
        close_initiator: c.close_initiator,
        goaway_error_code: c.goaway_error_code,
        client_cert_fingerprint: c.client_cert_fingerprint,
        tls_to_proxy: c.tls_to_proxy
      }
    )
    |> Repo.one()
    |> then(fn
      nil -> nil
      conn -> normalize_datetimes(conn)
    end)
  end

  defp fetch_connection_by_id("outbound", id, tenant_id) do
    from(c in "outbound_connections",
      where: c.id == type(^id, :binary_id) and c.tenant_id == type(^tenant_id, :binary_id),
      select: %{
        id: type(c.id, :string),
        pool_type: c.pool_type,
        host: c.host,
        port: c.port,
        connection_type: c.connection_type,
        tls_version: c.tls_version,
        cipher_suite: c.cipher_suite,
        alpn_protocol: c.alpn_protocol,
        server_cert_fingerprint: c.server_cert_fingerprint,
        server_cert_subject: c.server_cert_subject,
        server_cert_issuer: c.server_cert_issuer,
        server_cert_key_type: c.server_cert_key_type,
        server_cert_key_size: c.server_cert_key_size,
        server_cert_san: c.server_cert_san,
        server_cert_valid_from: c.server_cert_valid_from,
        server_cert_valid_until: c.server_cert_valid_until,
        instance_id: c.instance_id,
        handshake_duration_us: c.handshake_duration_us,
        tls_session_resumed: c.tls_session_resumed,
        key_exchange: c.key_exchange,
        key_exchange_would_refuse: c.key_exchange_would_refuse,
        key_exchange_offered: c.key_exchange_offered,
        max_concurrent_streams: c.max_concurrent_streams,
        initial_window_size: c.initial_window_size,
        connected_at: c.connected_at,
        disconnected_at: c.disconnected_at,
        close_reason: c.close_reason,
        total_request_count: c.total_request_count,
        connection_reuse_count: c.connection_reuse_count,
        bytes_sent: c.bytes_sent,
        bytes_received: c.bytes_received,
        tcp_connect_duration_us: c.tcp_connect_duration_us,
        goaway_error_code: c.goaway_error_code
      }
    )
    |> Repo.one()
    |> then(fn
      nil -> nil
      conn -> normalize_datetimes(conn)
    end)
  end

  defp count_active_filters(filters, subtab) do
    # Only count filters that apply to the current subtab
    skip_keys =
      if subtab == "inbound",
        do: @outbound_only_filter_keys,
        else: @inbound_only_filter_keys

    Enum.count(filters, fn {key, value} ->
      key not in skip_keys and value != "" and value != nil
    end)
  end

  # --- Database query functions ---

  defp query_connections("inbound", tenant_id, time_range, filters, opts) do
    limit = Keyword.get(opts, :limit, @page_size)
    offset = Keyword.get(opts, :offset, 0)

    "inbound_connections"
    |> base_inbound_query(tenant_id, time_range, Keyword.get(opts, :paused_at))
    |> apply_inbound_filters(filters)
    |> order_by([c], desc: c.connected_at)
    |> limit(^limit)
    |> offset(^offset)
    |> select([c], %{
      id: type(c.id, :string),
      connection_id: c.connection_id,
      connection_type: c.connection_type,
      client_ip: c.client_ip,
      client_port: c.client_port,
      target_host: c.target_host,
      target_port: c.target_port,
      tls_version: c.tls_version,
      cipher_suite: c.cipher_suite,
      alpn_protocol: c.alpn_protocol,
      sni_hostname: c.sni_hostname,
      proxy_cert_fingerprint: c.proxy_cert_fingerprint,
      proxy_cert_subject: c.proxy_cert_subject,
      proxy_cert_valid_until: c.proxy_cert_valid_until,
      instance_id: c.instance_id,
      server_cert_fingerprint: c.server_cert_fingerprint,
      server_cert_subject: c.server_cert_subject,
      server_cert_issuer: c.server_cert_issuer,
      handshake_duration_us: c.handshake_duration_us,
      connected_at: c.connected_at,
      disconnected_at: c.disconnected_at,
      close_reason: c.close_reason,
      auth_method: c.auth_method,
      total_request_count: c.total_request_count,
      bytes_sent: c.bytes_sent,
      bytes_received: c.bytes_received,
      streams_refused_count: c.streams_refused_count,
      streams_refused_reasons: c.streams_refused_reasons,
      local_ip: c.local_ip,
      local_port: c.local_port,
      time_to_first_request_ms: c.time_to_first_request_ms,
      idle_ms_at_close: c.idle_ms_at_close,
      client_max_concurrent_streams: c.client_max_concurrent_streams,
      client_initial_window_size: c.client_initial_window_size,
      close_initiator: c.close_initiator,
      goaway_error_code: c.goaway_error_code,
      tls_session_resumed: c.tls_session_resumed,
      key_exchange: c.key_exchange,
      key_exchange_would_refuse: c.key_exchange_would_refuse,
      client_offered_post_quantum: c.client_offered_post_quantum,
      client_id: type(c.client_id, :string),
      client_cert_fingerprint: c.client_cert_fingerprint,
      tls_to_proxy: c.tls_to_proxy
    })
    |> Repo.all()
    |> Enum.map(&normalize_datetimes/1)
  rescue
    error ->
      Logger.error("Failed to query inbound connections: #{inspect(error)}")
      []
  end

  defp query_connections("outbound", tenant_id, time_range, filters, opts) do
    limit = Keyword.get(opts, :limit, @page_size)
    offset = Keyword.get(opts, :offset, 0)

    "outbound_connections"
    |> base_outbound_query(tenant_id, time_range, Keyword.get(opts, :paused_at))
    |> apply_outbound_filters(filters)
    |> order_by([c], desc: c.connected_at)
    |> limit(^limit)
    |> offset(^offset)
    |> select([c], %{
      id: type(c.id, :string),
      pool_type: c.pool_type,
      host: c.host,
      port: c.port,
      connection_type: c.connection_type,
      tls_version: c.tls_version,
      cipher_suite: c.cipher_suite,
      alpn_protocol: c.alpn_protocol,
      server_cert_fingerprint: c.server_cert_fingerprint,
      server_cert_subject: c.server_cert_subject,
      server_cert_issuer: c.server_cert_issuer,
      server_cert_key_type: c.server_cert_key_type,
      server_cert_key_size: c.server_cert_key_size,
      server_cert_san: c.server_cert_san,
      server_cert_valid_from: c.server_cert_valid_from,
      server_cert_valid_until: c.server_cert_valid_until,
      instance_id: c.instance_id,
      handshake_duration_us: c.handshake_duration_us,
      max_concurrent_streams: c.max_concurrent_streams,
      initial_window_size: c.initial_window_size,
      connected_at: c.connected_at,
      disconnected_at: c.disconnected_at,
      close_reason: c.close_reason,
      total_request_count: c.total_request_count,
      connection_reuse_count: c.connection_reuse_count,
      bytes_sent: c.bytes_sent,
      bytes_received: c.bytes_received,
      tcp_connect_duration_us: c.tcp_connect_duration_us,
      goaway_error_code: c.goaway_error_code,
      tls_session_resumed: c.tls_session_resumed,
      key_exchange: c.key_exchange,
      key_exchange_would_refuse: c.key_exchange_would_refuse,
      key_exchange_offered: c.key_exchange_offered
    })
    |> Repo.all()
    |> Enum.map(&normalize_datetimes/1)
  rescue
    error ->
      Logger.error("Failed to query outbound connections: #{inspect(error)}")
      []
  end

  defp base_inbound_query(table, tenant_id, time_range, paused_at) do
    table
    |> base_connection_query(tenant_id, time_range, paused_at)
  end

  defp base_outbound_query(table, tenant_id, time_range, paused_at) do
    table
    |> base_connection_query(tenant_id, time_range, paused_at)
  end

  # While paused both ends of the window are pinned to the anchor: the lower
  # bound stops sliding and the upper bound keeps connections opened after the
  # pause out of a reloaded view.
  #
  # The lower bound selects connections that were ALIVE during the window, not
  # ones that were opened in it. A connection's id (UUIDv7) encodes only the
  # moment it was accepted, and a pooled or tunnelled connection routinely
  # outlives the selected range, so an id floor on its own drops exactly the
  # long-lived connections this tab exists to show.
  defp base_connection_query(table, tenant_id, time_range, paused_at) do
    query = from(c in table, where: c.tenant_id == type(^tenant_id, :binary_id))

    {from_dt, to_dt} = window_bounds(time_range, paused_at)

    query
    |> apply_window_floor(from_dt)
    |> apply_window_ceiling(to_dt)
  end

  # A relative range slides with the reference instant; a custom range brings
  # its own absolute bounds and is only capped at the pause anchor, so a frozen
  # view cannot grow. A custom range that failed to parse leaves the end it
  # could not read unbounded rather than inventing one.
  defp window_bounds(minutes, paused_at) when is_integer(minutes) and minutes > 0 do
    {DateTime.add(FrozenWindow.now(paused_at), -minutes, :minute),
     FrozenWindow.cap(nil, paused_at)}
  end

  defp window_bounds({from_dt, to_dt}, paused_at) do
    {from_dt, FrozenWindow.cap(to_dt, paused_at)}
  end

  defp window_bounds(_time_range, paused_at), do: {nil, FrozenWindow.cap(nil, paused_at)}

  defp apply_window_floor(query, nil), do: query

  defp apply_window_floor(query, %DateTime{} = from_dt) do
    floor_id = UUIDv7.from_datetime(from_dt)
    floor_naive = DateTime.to_naive(from_dt)

    where(
      query,
      [c],
      c.id >= type(^floor_id, :binary_id) or is_nil(c.disconnected_at) or
        c.disconnected_at >= type(^floor_naive, :naive_datetime_usec)
    )
  end

  defp apply_window_ceiling(query, nil), do: query

  defp apply_window_ceiling(query, %DateTime{} = to_dt) do
    ceiling_id = UUIDv7.upper_bound(to_dt)
    where(query, [c], c.id <= type(^ceiling_id, :binary_id))
  end

  defp apply_inbound_filters(query, filters) do
    query
    |> maybe_filter_host(filters, :target_host)
    |> maybe_filter_connection_type(filters)
    |> maybe_filter_status(filters)
    |> maybe_filter_close_reason(filters)
    |> maybe_filter_key_exchange(filters)
    |> maybe_filter_connection_id(filters, :inbound)
    |> maybe_filter_client(filters)
  end

  defp apply_outbound_filters(query, filters) do
    query
    |> maybe_filter_host(filters, :host)
    |> maybe_filter_pool_type(filters)
    |> maybe_filter_status(filters)
    |> maybe_filter_close_reason(filters)
    |> maybe_filter_key_exchange(filters)
    |> maybe_filter_connection_id(filters, :outbound)
  end

  defp maybe_filter_host(query, %{"host" => ""}, _field), do: query
  defp maybe_filter_host(query, %{"host" => nil}, _field), do: query

  defp maybe_filter_host(query, %{"host" => pattern}, field) do
    terms = QueryBuilder.parse_or_terms(pattern)

    case terms do
      [] ->
        query

      [single] ->
        p = "%#{QueryBuilder.escape_like_pattern(single)}%"

        case field do
          :target_host -> where(query, [c], ilike(c.target_host, ^p))
          :host -> where(query, [c], ilike(c.host, ^p))
        end

      multiple ->
        condition =
          Enum.reduce(multiple, dynamic(false), fn term, acc ->
            p = "%#{QueryBuilder.escape_like_pattern(term)}%"

            case field do
              :target_host -> dynamic([c], ^acc or ilike(c.target_host, ^p))
              :host -> dynamic([c], ^acc or ilike(c.host, ^p))
            end
          end)

        where(query, [c], ^condition)
    end
  end

  defp maybe_filter_host(query, _filters, _field), do: query

  defp maybe_filter_connection_type(query, %{"connection_type" => ""}), do: query
  defp maybe_filter_connection_type(query, %{"connection_type" => nil}), do: query

  defp maybe_filter_connection_type(query, %{"connection_type" => "all_http"}) do
    where(query, [c], c.connection_type in ["http", "https", "http2"])
  end

  defp maybe_filter_connection_type(query, %{"connection_type" => type}) do
    where(query, [c], c.connection_type == ^type)
  end

  defp maybe_filter_connection_type(query, _), do: query

  # The kinds of `Alternera.SSL.KeyExchange.kind/2`, in SQL, matching names
  # without regard to case as `KeyExchange.post_quantum?/1` does.
  defp maybe_filter_key_exchange(query, %{"key_exchange" => "post_quantum"}) do
    where(query, [c], ilike(c.key_exchange, "%mlkem%") or ilike(c.key_exchange, "%kyber%"))
  end

  # Every connection whose pill reads Classical: TLS 1.3 with a classical
  # group, and any TLS 1.2 connection.
  defp maybe_filter_key_exchange(query, %{"key_exchange" => "classical"}) do
    tls13 = KeyExchange.tls13_spellings()

    where(
      query,
      [c],
      not is_nil(c.tls_version) and c.tls_version != "" and
        (c.tls_version not in ^tls13 or not is_nil(c.key_exchange)) and
        (is_nil(c.key_exchange) or
           (not ilike(c.key_exchange, "%mlkem%") and not ilike(c.key_exchange, "%kyber%")))
    )
  end

  defp maybe_filter_key_exchange(query, %{"key_exchange" => "tls12"}) do
    tls13 = KeyExchange.tls13_spellings()

    where(
      query,
      [c],
      not is_nil(c.tls_version) and c.tls_version != "" and c.tls_version not in ^tls13 and
        (is_nil(c.key_exchange) or
           (not ilike(c.key_exchange, "%mlkem%") and not ilike(c.key_exchange, "%kyber%")))
    )
  end

  defp maybe_filter_key_exchange(query, %{"key_exchange" => "none"}) do
    where(query, [c], is_nil(c.tls_version) or c.tls_version == "")
  end

  defp maybe_filter_key_exchange(query, _filters), do: query

  defp maybe_filter_pool_type(query, %{"pool_type" => ""}), do: query
  defp maybe_filter_pool_type(query, %{"pool_type" => nil}), do: query

  defp maybe_filter_pool_type(query, %{"pool_type" => type}) do
    where(query, [c], c.pool_type == ^type)
  end

  defp maybe_filter_pool_type(query, _), do: query

  # Value is a clients.id UUID — the select only emits DB-sourced values,
  # and URL params are sanitized in build_initial_filters/2, so the :error
  # branch is defense in depth for any future unvalidated write into
  # conn_filters. It must not fail silently: dropping the predicate returns
  # unfiltered results while the badge still counts the filter as active.
  defp maybe_filter_client(query, %{"client_id" => id}) when is_binary(id) and id != "" do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        where(query, [c], c.client_id == type(^uuid, :binary_id))

      :error ->
        Logger.warning("Ignoring invalid client_id filter value: #{inspect(id)}")
        query
    end
  end

  defp maybe_filter_client(query, _filters), do: query

  defp maybe_filter_status(query, %{"status" => ""}), do: query
  defp maybe_filter_status(query, %{"status" => nil}), do: query

  defp maybe_filter_status(query, %{"status" => "active"}) do
    where(query, [c], is_nil(c.disconnected_at))
  end

  defp maybe_filter_status(query, %{"status" => "closed"}) do
    where(query, [c], not is_nil(c.disconnected_at))
  end

  defp maybe_filter_status(query, _), do: query

  defp maybe_filter_close_reason(query, %{"close_reason" => ""}), do: query
  defp maybe_filter_close_reason(query, %{"close_reason" => nil}), do: query

  defp maybe_filter_close_reason(query, %{"close_reason" => pattern}) do
    case QueryBuilder.parse_or_terms(pattern) do
      [] ->
        query

      [single] ->
        p = "%#{QueryBuilder.escape_like_pattern(single)}%"
        where(query, [c], ilike(c.close_reason, ^p))

      multiple ->
        condition =
          Enum.reduce(multiple, dynamic(false), fn term, acc ->
            p = "%#{QueryBuilder.escape_like_pattern(term)}%"
            dynamic([c], ^acc or ilike(c.close_reason, ^p))
          end)

        where(query, ^condition)
    end
  end

  defp maybe_filter_close_reason(query, _), do: query

  defp maybe_filter_connection_id(query, %{"connection_id" => ""}, _subtab), do: query
  defp maybe_filter_connection_id(query, %{"connection_id" => nil}, _subtab), do: query

  defp maybe_filter_connection_id(query, %{"connection_id" => id}, subtab) do
    id = String.trim(id)

    cond do
      # The Connection ID shown in the inbound details panel is the numeric
      # per-connection id (stored as text). Outbound rows don't have one —
      # a numeric search there can't match anything.
      subtab == :inbound and id =~ ~r/^\d+$/ ->
        where(query, [c], c.connection_id == ^id)

      match?({:ok, _}, Ecto.UUID.cast(id)) ->
        where(query, [c], c.id == type(^id, :binary_id))

      true ->
        where(query, [c], false)
    end
  end

  defp maybe_filter_connection_id(query, _, _subtab), do: query

  defp put_time_range_params(params, socket) do
    time_range = socket.assigns.conn_time_range

    params
    |> Map.put("time_range", to_string(time_range))
    |> then(fn p ->
      if time_range == :custom do
        p
        |> Map.put("date_from", socket.assigns.date_from)
        |> Map.put("date_to", socket.assigns.date_to)
      else
        p
      end
    end)
  end

  defp default_stats do
    %{
      active: 0,
      total_requests: 0,
      total_bytes: 0,
      avg_handshake_us: nil,
      post_quantum: 0,
      key_exchange_known: 0
    }
  end

  defp subtab_query_parts("inbound"),
    do: {"inbound_connections", &base_inbound_query/4, &apply_inbound_filters/2}

  defp subtab_query_parts("outbound"),
    do: {"outbound_connections", &base_outbound_query/4, &apply_outbound_filters/2}

  # The statistics panel, read for the subtab on screen. Every read goes
  # through here, whether it comes with a list load or from the stats tick,
  # so both look at the same subtab, tenant and pause anchor, and every read
  # records when it finished and how long it took.
  #
  # read_connection_stats/1 is the read over what the list would load now:
  # the effective time range is worked out afresh, since a relative range
  # slides. The handlers that load a list for a range or filters they have
  # not assigned yet pass those in.
  defp read_connection_stats(socket) do
    read_connection_stats(socket, get_effective_time_range(socket), socket.assigns.conn_filters)
  end

  defp read_connection_stats(socket, time_range, filters) do
    if Offline.away?(), do: socket, else: do_read_connection_stats(socket, time_range, filters)
  end

  defp do_read_connection_stats(socket, time_range, filters) do
    {stats, finished_at, duration_ms} =
      StatsRefresh.timed(fn ->
        load_connection_stats(
          socket.assigns.subtab,
          socket.assigns.tenant_id,
          time_range,
          filters,
          socket.assigns[:paused_at]
        )
      end)

    socket
    |> assign(:conn_stats, stats)
    |> assign(:conn_stats_read_at, finished_at)
    |> assign(:conn_stats_read_ms, duration_ms)
  end

  # The re-read on the parent's stats tick (every 5s while this tab is the
  # active one and the browser tab is visible): the statistics, and nothing
  # else, are read again once StatsRefresh.due?/3 finds them old enough. Not
  # while paused, when the window is frozen and the statistics cannot change.
  defp refresh_connection_stats(
         %{assigns: %{initialized: true, conn_paused: false}} = socket,
         now_ms
       ) do
    assigns = socket.assigns

    if assigns.tenant_id && map_size(assigns.filter_errors) == 0 &&
         StatsRefresh.due?(now_ms, assigns.conn_stats_read_at, assigns.conn_stats_read_ms) do
      read_connection_stats(socket)
    else
      socket
    end
  end

  defp refresh_connection_stats(socket, _now_ms), do: socket

  defp load_connection_stats(subtab, tenant_id, time_range, filters, paused_at) do
    {table, base_fn, filter_fn} = subtab_query_parts(subtab)

    base = base_fn.(table, tenant_id, time_range, paused_at) |> filter_fn.(filters)

    stats =
      base
      |> select([c], %{
        active: count(fragment("CASE WHEN ? IS NULL THEN 1 END", c.disconnected_at)),
        total_requests: coalesce(sum(c.total_request_count), 0),
        total_bytes:
          fragment(
            "COALESCE(SUM(?), 0) + COALESCE(SUM(?), 0)",
            c.bytes_sent,
            c.bytes_received
          ),
        avg_handshake_us: avg(c.handshake_duration_us),
        # The Post-quantum tile: connections whose group has ML-KEM, out of
        # the TLS connections whose kind is known (see KeyExchange.kind/2: a
        # TLS 1.3 row with no recorded group says nothing).
        post_quantum:
          count(
            fragment(
              "CASE WHEN ? ILIKE '%mlkem%' OR ? ILIKE '%kyber%' THEN 1 END",
              c.key_exchange,
              c.key_exchange
            )
          ),
        key_exchange_known:
          count(
            fragment(
              "CASE WHEN ? <> '' AND (? IS NOT NULL OR ? NOT IN ('TLS 1.3', 'TLSv1.3')) THEN 1 END",
              c.tls_version,
              c.key_exchange,
              c.tls_version
            )
          )
      })
      |> Repo.one()

    if stats do
      %{
        active: stats.active,
        total_requests: decimal_to_integer(stats.total_requests),
        total_bytes: decimal_to_integer(stats.total_bytes),
        avg_handshake_us: stats.avg_handshake_us,
        post_quantum: stats.post_quantum,
        key_exchange_known: stats.key_exchange_known
      }
    else
      default_stats()
    end
  rescue
    error ->
      Logger.error("Failed to load connection stats: #{inspect(error)}")
      default_stats()
  end

  defp format_post_quantum_share(%{key_exchange_known: 0}), do: "-"

  # Whole percent, except that a share above 0 never reads "0%" and one
  # below all never reads "100%": 1 of 300 is "<1%", 299 of 300 ">99%".
  defp format_post_quantum_share(%{post_quantum: pq, key_exchange_known: known}) do
    share = pq * 100 / known

    cond do
      pq > 0 and share < 1 -> "<1%"
      pq < known and share > 99 -> ">99%"
      true -> "#{round(share)}%"
    end
  end

  defp format_handshake(nil), do: "-"

  defp format_handshake(avg_us), do: format_us(Decimal.to_float(avg_us))

  defp decimal_to_integer(%Decimal{} = d), do: Decimal.to_integer(d)
  defp decimal_to_integer(val) when is_integer(val), do: val
  defp decimal_to_integer(_), do: 0

  # Raw Ecto queries against string table names return NaiveDateTime.
  # The expandable table component needs DateTime for shift_zone/3.
  defp normalize_datetimes(row) do
    row
    |> maybe_to_utc_datetime(:connected_at)
    |> maybe_to_utc_datetime(:disconnected_at)
    |> maybe_to_utc_datetime(:proxy_cert_valid_until)
    |> maybe_to_utc_datetime(:server_cert_valid_from)
    |> maybe_to_utc_datetime(:server_cert_valid_until)
  end

  defp maybe_to_utc_datetime(row, key) do
    case Map.get(row, key) do
      %NaiveDateTime{} = ndt -> Map.put(row, key, DateTime.from_naive!(ndt, "Etc/UTC"))
      _ -> row
    end
  end

  # Map internal filter keys to URL param keys.
  #
  # `host` and `status` are prefixed because every monitor tab shares one query
  # string and the Passthrough and HTTP tabs read those two: an HTTP status of
  # 500 followed the user here and counted as an active filter over an
  # unfiltered list, and a Status of Active followed them back out.
  @conn_filter_url_keys %{
    "connection_type" => "conn_type",
    "pool_type" => "pool_type",
    "host" => "conn_host",
    "status" => "conn_status",
    "close_reason" => "close_reason",
    "key_exchange" => "key_exchange",
    "connection_id" => "connection_id",
    "client_id" => "client"
  }

  defp conn_filters_to_url_params(filters) do
    for {filter_key, url_key} <- @conn_filter_url_keys,
        value = Map.get(filters, filter_key, ""),
        into: %{} do
      {url_key, value}
    end
  end

  defp notify_parent(msg) do
    send(self(), {:connections_tab, msg})
  end
end
