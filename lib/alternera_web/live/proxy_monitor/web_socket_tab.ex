defmodule AlterneraWeb.ProxyMonitor.WebSocketTab do
  @moduledoc """
  LiveComponent for the WebSocket Sessions tab in the Proxy Monitor.

  Displays WebSocket session data with filtering, pagination, and details view.

  This component owns its data, filters, sorting, and pagination - the parent only
  handles routing real-time updates and URL synchronization.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.NotificationHelpers, only: [notify_error: 2]

  require Logger
  require Ash.Query

  import AlterneraWeb.Components.WebSocketSessionComponents,
    only: [websocket_session_table: 1]

  import Ecto.Query, only: [dynamic: 1, dynamic: 2, from: 2, select: 3]

  alias Alternera.DataMasker
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.WebSocketSession
  alias Alternera.Repo
  alias Alternera.Search.QueryBuilder
  alias AlterneraWeb.Live.Shared.FrozenWindow
  alias AlterneraWeb.Live.Shared.MaskingReveal
  alias AlterneraWeb.Periods
  alias AlterneraWeb.ProxyMonitor.PaginationHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.InitialLoad
  alias AlterneraWeb.ProxyMonitor.Shared.Offline
  alias AlterneraWeb.ProxyMonitor.Shared.RangeLimit
  alias AlterneraWeb.ProxyMonitor.Shared.RowExpansion
  alias AlterneraWeb.ProxyMonitor.Shared.ScanCap
  alias AlterneraWeb.ProxyMonitor.Shared.StatsRefresh
  alias AlterneraWeb.ProxyMonitor.Shared.TabVisit

  # URL param carrying this tab's expanded rows (see RowExpansion).
  @expanded_param "websocket_expanded"

  # URL param carrying the page, so a reload or a shared link lands on it.
  # Published with the expanded rows after every load, which is also where a
  # page past the end has been clamped; page 1 publishes "" (param dropped).
  # The parent also lists it among this tab's filter keys, so a filter set
  # from elsewhere ("Show Traffic" on a connection) starts on page 1 too.
  @page_param "ws_page"

  # The URL key each filter is written under. Every monitor tab shares one
  # query string, so a key another tab also reads is a filter that follows the
  # user from tab to tab: `url` and `status` belong to the HTTP tab, where a
  # status of 500 left the session list alone but zeroed the statistics
  # above it. The form's own field names are unchanged.
  @url_keys %{
    "url" => "ws_url",
    "status" => "ws_status",
    "upstream_host" => "upstream_host",
    "inbound_connection_id" => "inbound_connection_id"
  }

  @page_size 20

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:ws_stats, default_stats())
     # When the statistics were last read and how long that took, in
     # monotonic ms: what StatsRefresh.due?/3 decides the tick's re-read on.
     |> assign(:ws_stats_read_at, nil)
     |> assign(:ws_stats_read_ms, nil)
     |> assign(:ws_session_filters, default_filters())
     |> assign(:ws_session_active_filter_count, 0)
     |> assign(:ws_time_range, 60)
     |> assign(:time_anchor, nil)
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     |> assign(:ws_page, 1)
     |> assign(:ws_per_page, @page_size)
     |> assign(:ws_displayed_count, 0)
     |> assign(:has_next_page, false)
     |> assign(:new_ws_sessions_count, 0)
     |> assign(:paused, false)
     |> assign(:paused_at, nil)
     |> assign(:pending_updates, 0)
     |> assign(:ws_session_filter_timer, nil)
     |> assign(:ws_session_filter_ref, nil)
     |> assign(:loading, false)
     |> assign(:filter_errors, %{})
     |> assign(:expanded_rows, MapSet.new())
     |> assign(:loaded_rows, [])
     |> assign(:ws_row_ids, [])
     |> assign(:ws_window_to_id, nil)
     |> assign(:scan_capped_from, nil)
     |> assign(:scan_capped_to, nil)
     |> assign(:scan_cap_limit, nil)
     |> stream(:websocket_sessions, [])}
  end

  @impl true
  # The first page, after the connected mount's first render
  # (`Shared.InitialLoad`).
  def update(%{initial_load: true}, socket) do
    case InitialLoad.take(socket) do
      {:load, _arg, socket} -> {:ok, load_websocket_data(socket)}
      {:skip, socket} -> {:ok, socket}
    end
  end

  def update(%{websocket_session: session, session_event: event}, socket) do
    # Handle real-time WebSocket session updates from parent
    socket = handle_session_update(socket, event, session)
    {:ok, socket}
  end

  def update(%{ws_stats_update: stats}, socket) do
    {:ok, assign(socket, :ws_stats, stats)}
  end

  def update(%{stats_tick: now_ms}, socket) do
    {:ok, refresh_session_stats(socket, now_ms)}
  end

  def update(%{apply_filters: filters, filter_ref: ref}, socket) do
    # Handle debounced filter application — ignore stale refs
    if ref == socket.assigns.ws_session_filter_ref do
      {:ok, apply_filters_immediately(socket, filters)}
    else
      {:ok, assign(socket, :loading, false)}
    end
  end

  def update(%{expand_row: row_id}, socket) do
    expanded_rows = MapSet.put(socket.assigns.expanded_rows, row_id)
    RowExpansion.notify(@expanded_param, expanded_rows)
    {:ok, assign(socket, :expanded_rows, expanded_rows)}
  end

  def update(%{collapse_row: row_id}, socket) do
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, row_id)
    RowExpansion.notify(@expanded_param, expanded_rows)

    {:ok,
     socket
     |> assign(:expanded_rows, expanded_rows)
     |> MaskingReveal.forget_row(row_id)}
  end

  def update(%{clear_filters: true}, socket) do
    {:ok, do_clear_ws_session_filters(socket)}
  end

  def update(%{refresh: true} = assigns, socket) do
    # The parent sends the current anchor with the refresh; on resume it is
    # already nil there while this component's own copy still says paused.
    socket = assign(socket, :paused_at, assigns[:paused_at])

    # Refresh data when tab becomes visible again (after being paused/hidden)
    # Only refresh if on page 1 - if user is browsing history (page > 1), don't disrupt them
    # Also don't refresh if user has expanded rows (they're looking at details)
    has_expanded = MapSet.size(socket.assigns.expanded_rows) > 0

    if socket.assigns.ws_page == 1 and not has_expanded do
      {:ok, load_websocket_data(socket)}
    else
      {:ok, socket}
    end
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
      |> assign(:ws_time_range, :custom)
      |> assign(:time_anchor, nil)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)
      |> assign(:ws_page, 1)

    socket =
      if map_size(filter_errors) == 0 do
        load_websocket_data(socket)
      else
        socket
      end

    {:ok, socket}
  end

  def update(%{set_time_range: time_range} = update, socket) do
    socket =
      socket
      |> assign(:ws_time_range, time_range)
      |> assign(:time_anchor, update[:set_time_anchor])
      |> assign(:date_from, "")
      |> assign(:date_to, "")
      |> assign(:filter_errors, %{})
      |> assign(:ws_page, 1)
      |> load_websocket_data()

    {:ok, socket}
  end

  def update(assigns, socket) do
    {socket, reload?} = MaskingReveal.sync_component(socket, assigns)

    socket =
      socket
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:current_user, assigns[:current_user])
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:range_limit, assigns[:range_limit] || RangeLimit.default_minutes())
      |> assign(:stats_collapsed, assigns[:stats_collapsed] || false)
      # Parent tracks paused and pending_updates globally
      |> assign(:paused, assigns[:initial_paused] || false)
      |> assign(:paused_at, assigns[:paused_at])
      |> assign(:pending_updates, assigns[:pending_updates] || 0)
      |> maybe_initialize(assigns)
      |> reload_for_masking(reload?)

    {:ok, socket}
  end

  # The viewer lost the permission to look at masked values while rows on
  # screen were showing some. Stream rows do not re-render, so the page is
  # read again.
  defp reload_for_masking(socket, false), do: socket

  defp reload_for_masking(socket, true) do
    if map_size(socket.assigns.filter_errors) == 0 do
      load_websocket_data(socket)
    else
      socket
    end
  end

  defp maybe_initialize(socket, assigns) do
    socket = TabVisit.reset_on_revisit(socket, assigns)

    if socket.assigns.initialized do
      socket
    else
      # Load initial values from parent (URL params)
      initial_filters = assigns[:initial_ws_session_filters] || default_filters()
      initial_time_range = assigns[:initial_time_range] || 60
      initial_date_from = assigns[:initial_date_from] || ""
      initial_date_to = assigns[:initial_date_to] || ""

      {initial_date_from, initial_date_to} =
        if initial_time_range == :custom do
          RangeLimit.default_dates(
            initial_date_from,
            initial_date_to,
            assigns[:range_limit],
            assigns[:timezone] || "UTC",
            assigns[:paused_at]
          )
        else
          {initial_date_from, initial_date_to}
        end

      initial_filter_errors =
        validate_ws_filters(initial_filters)
        |> then(fn errors ->
          if initial_time_range == :custom do
            FilterHelpers.validate_date_range_fields(errors, initial_date_from, initial_date_to)
          else
            errors
          end
        end)

      socket
      |> assign(:initialized, true)
      # Restore expansion from the URL on first init only; from then on the
      # local set is authoritative and pushes changes back to the URL.
      |> assign(:expanded_rows, RowExpansion.parse(assigns[:initial_expanded]))
      |> assign(:ws_session_filters, initial_filters)
      |> assign(:ws_session_active_filter_count, count_active_filters(initial_filters))
      |> assign(:filter_errors, initial_filter_errors)
      |> assign(:ws_time_range, initial_time_range)
      |> assign(:time_anchor, assigns[:initial_time_anchor])
      |> assign(:date_from, initial_date_from)
      |> assign(:date_to, initial_date_to)
      |> assign(:ws_page, SafeParams.to_page(assigns[:initial_page]))
      |> InitialLoad.start()
    end
  end

  # Event handlers - component owns all event handling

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

  # The peek button beside a masked value: the stored value of that one
  # ref, for a viewer who may look at it (MaskingReveal.peek/3 reads the
  # permission again). Only that value and its button change, in place: the
  # row is not inserted again, which would morph it back to what the server
  # renders and move the page under the viewer.
  def handle_event("reveal_masked_value", %{"row" => ref}, socket) do
    had_peeked? = MaskingReveal.had_peeked?(socket)

    case MaskingReveal.peek(socket, ref, "WebSocketTab") do
      {:ok, socket, _ref} ->
        {:noreply, socket}

      {:error, socket, message} ->
        {:noreply, socket |> reload_for_masking(had_peeked?) |> notify_error(message)}
    end
  end

  def handle_event("hide_masked_value", %{"row" => ref}, socket) do
    case MaskingReveal.hide(socket, ref, "WebSocketTab") do
      {:redraw, socket, %{row_id: row_id}} -> {:noreply, redraw_row(socket, row_id)}
      {socket, _ref} -> {:noreply, socket}
    end
  end

  def handle_event("toggle_stats", _params, socket) do
    notify_parent({:toggle_stats, nil})
    {:noreply, socket}
  end

  def handle_event("update_ws_session_filters", params, socket) do
    filters = Map.get(params, "filters", %{})

    # Cancel previous timer if it exists
    if socket.assigns[:ws_session_filter_timer] do
      Process.cancel_timer(socket.assigns.ws_session_filter_timer)
    end

    # Check if clearing a field (should apply immediately)
    is_clearing = clearing_filter?(socket.assigns.ws_session_filters, filters)

    # For text inputs, use debounce (unless clearing)
    should_debounce =
      has_text_input_changes?(socket.assigns.ws_session_filters, filters) and
        not is_clearing

    if should_debounce do
      # Debounce text inputs by 300ms
      ref = make_ref()

      timer =
        Process.send_after(self(), {:apply_ws_session_filters, __MODULE__, filters, ref}, 300)

      socket =
        socket
        |> assign(:ws_session_filters, filters)
        |> assign(:ws_session_filter_timer, timer)
        |> assign(:ws_session_filter_ref, ref)
        |> assign(:loading, true)
        |> assign(:filter_errors, validate_ws_filters(filters))

      {:noreply, socket}
    else
      # Apply filters immediately for dropdowns or when clearing
      # Invalidate any pending debounce so a stale timer can't overwrite
      socket =
        socket
        |> assign(:ws_session_filter_ref, nil)
        |> apply_filters_immediately(filters)

      {:noreply, socket}
    end
  end

  def handle_event("clear_ws_session_filters", _params, socket) do
    {:noreply, do_clear_ws_session_filters(socket)}
  end

  # "" is the option naming an earlier window the range's ‹ › stepped back
  # to: nothing to change.
  def handle_event("change_ws_time_range", %{"time_range" => ""}, socket),
    do: {:noreply, socket}

  def handle_event("change_ws_time_range", %{"time_range" => "custom"}, socket) do
    timezone = socket.assigns.timezone

    {date_from, date_to} =
      FilterHelpers.default_custom_date_range(
        socket.assigns.date_from,
        socket.assigns.date_to,
        timezone
      )

    socket =
      socket
      |> assign(:ws_time_range, :custom)
      |> assign(:time_anchor, nil)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, %{})

    notify_parent({:url_params_changed, range_picked_params(socket)})

    {:noreply, socket}
  end

  def handle_event("change_ws_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = DatetimeHelpers.parse_time_range(time_range_str, 60)

    socket =
      socket
      |> assign(:ws_time_range, time_range)
      |> assign(:time_anchor, nil)
      |> assign(:filter_errors, %{})
      |> assign(:ws_page, 1)
      |> load_websocket_data()

    # The parent strips every filter key this tab owns from the URL unless the
    # message repeats it, so the filters ride along or a reload afterwards
    # would come back unfiltered.
    notify_parent({:url_params_changed, range_picked_params(socket)})

    {:noreply, socket}
  end

  def handle_event("change_ws_date_range", %{"ws_date_from" => date_from}, socket) do
    handle_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_ws_date_range", %{"ws_date_to" => date_to}, socket) do
    handle_date_range_change(socket, socket.assigns.date_from, date_to)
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

  def handle_event("refresh", _params, socket) do
    socket =
      socket
      |> assign(:ws_page, 1)
      |> load_websocket_data()

    {:noreply, socket}
  end

  def handle_event("toggle_pause", _params, socket) do
    new_paused = !socket.assigns.paused

    socket =
      if new_paused do
        assign(socket, :paused, true)
      else
        socket
        |> assign(:paused, false)
        |> assign(:pending_updates, 0)
        |> load_websocket_data()
      end

    # Notify parent to update StreamBuffer pause state
    send(self(), {:websocket_pause_changed, new_paused})

    {:noreply, socket}
  end

  def handle_event("view_ws_messages", params, socket) do
    # Forward to parent for tab navigation
    notify_parent({:view_ws_messages, params})
    {:noreply, socket}
  end

  def handle_event("show_connection", %{"connection-id" => conn_id}, socket) do
    filter_params =
      %{
        "monitor_tab" => "connections",
        "connection_id" => conn_id,
        "connection_subtab" => "inbound"
      }
      |> put_time_range_params(socket)

    notify_parent({:url_params_changed, filter_params})
    {:noreply, socket}
  end

  # Private functions

  defp do_clear_ws_session_filters(socket) do
    initial_filters = default_filters()

    notify_parent({:url_params_changed, Map.new(Map.values(@url_keys), &{&1, ""})})

    socket
    |> assign(:ws_session_filters, initial_filters)
    |> assign(:ws_session_active_filter_count, 0)
    |> assign(:filter_errors, %{})
    |> assign(:ws_page, 1)
    |> load_websocket_data()
  end

  # Stream rows do not re-render when an assign changes, so a row whose
  # panel opens or closes is inserted again: the masked row of the page, or
  # the one the database holds for a row that arrived live. (A peek does
  # not come here: it changes its value in place.)
  defp redraw_row(socket, row_id) do
    case Enum.find(socket.assigns.loaded_rows, &(to_string(&1.id) == row_id)) do
      nil ->
        # Live-inserted rows never enter loaded_rows — fall back to the DB
        # so the toggle still re-renders the row (panel visibility is
        # server-rendered inline style).
        case fetch_session_for_row(row_id, socket) do
          nil ->
            Logger.warning("[WS Sessions] Session #{row_id} not found to draw the row again")
            socket

          session ->
            stream_insert(socket, :websocket_sessions, session)
        end

      row ->
        stream_insert(socket, :websocket_sessions, row)
    end
  end

  defp default_stats do
    %{
      active_sessions: 0,
      total_sessions: 0,
      messages_sent: 0,
      messages_received: 0
    }
  end

  defp default_filters do
    %{
      "url" => "",
      "status" => "all",
      "upstream_host" => "",
      "inbound_connection_id" => ""
    }
  end

  # A live session lands where the list query would put it, or nowhere:
  #
  #   * a row already on the page is replaced in place, or removed once it
  #     stops matching (a close under the "active" status filter);
  #   * any other session that matches the filters and the window is placed
  #     by id, the page's order, and only when it falls inside the page — a
  #     close of an hour-old session belongs on a later page, not on top;
  #   * off page 1 only a newly created matching session counts as new.
  #
  # Nothing is counted while paused: StreamBuffer holds broadcasts back then,
  # and the parent counts the pending rows from the database instead.
  defp handle_session_update(socket, event, session) do
    session = DataMasker.mask_session_for_display(session, socket.assigns.tenant_id)
    id = to_string(session.id)

    shown? =
      session_passes_filters?(session, socket.assigns.ws_session_filters) and
        session_in_window?(id, socket.assigns.ws_window_to_id)

    cond do
      socket.assigns.paused ->
        socket

      socket.assigns.ws_page != 1 ->
        if event == :websocket_session_created and shown?,
          do: update(socket, :new_ws_sessions_count, &(&1 + 1)),
          else: socket

      true ->
        apply_to_first_page(socket, id, session, shown?)
    end
  end

  defp apply_to_first_page(socket, id, session, shown?) do
    row_ids = socket.assigns.ws_row_ids

    case {id in row_ids, shown?} do
      {true, true} ->
        stream_insert(socket, :websocket_sessions, session)

      {true, false} ->
        socket
        |> stream_delete(:websocket_sessions, session)
        |> put_row_ids(List.delete(row_ids, id))

      {false, true} ->
        place_session(socket, id, session)

      {false, false} ->
        socket
    end
  end

  # Page 1 is sorted by id, newest first. A session older than every row on a
  # full page belongs on a later one.
  defp place_session(socket, id, session) do
    %{ws_row_ids: row_ids, ws_per_page: per_page} = socket.assigns
    index = Enum.count(row_ids, &(&1 > id))

    if index < per_page do
      socket
      |> stream_insert(:websocket_sessions, session, at: index, limit: per_page)
      |> put_row_ids(row_ids |> List.insert_at(index, id) |> Enum.take(per_page))
    else
      socket
    end
  end

  defp put_row_ids(socket, row_ids) do
    socket
    |> assign(:ws_row_ids, row_ids)
    |> assign(:ws_displayed_count, length(row_ids))
  end

  # The list's window selects sessions alive during it (see
  # `build_session_query/5`). A live update is about a session alive now, so
  # only the window's end can exclude it: a session that connected after a
  # custom range ended never overlaps that range.
  defp session_in_window?(_id, nil), do: true
  defp session_in_window?(id, window_to_id), do: id <= window_to_id

  defp session_passes_filters?(session, filters) do
    url_match = session_url_matches?(session, filters["url"])
    status_match = session_status_matches?(session, filters["status"])
    host_match = session_host_matches?(session, filters["upstream_host"])
    conn_match = session_connection_matches?(session, filters["inbound_connection_id"])

    url_match and status_match and host_match and conn_match
  end

  defp session_url_matches?(_session, nil), do: true
  defp session_url_matches?(_session, ""), do: true

  defp session_url_matches?(session, url_filter) do
    terms = QueryBuilder.parse_or_terms(url_filter)
    # Path only — the row renders `strip_query_params/1`, and the two queries
    # below match the same half.
    value = session |> Map.get(:upstream_url) |> QueryBuilder.url_path() |> String.downcase()
    Enum.any?(terms, fn term -> String.contains?(value, String.downcase(term)) end)
  end

  defp session_status_matches?(_session, nil), do: true
  defp session_status_matches?(_session, ""), do: true
  defp session_status_matches?(_session, "all"), do: true

  defp session_status_matches?(session, "active") do
    status = Map.get(session, :status) || ""
    status in ["connecting", "connected"]
  end

  defp session_status_matches?(session, "disconnected") do
    status = Map.get(session, :status) || ""
    status == "closed"
  end

  defp session_status_matches?(_session, _invalid), do: true

  defp session_host_matches?(_session, nil), do: true
  defp session_host_matches?(_session, ""), do: true

  defp session_host_matches?(session, host_filter) do
    terms = QueryBuilder.parse_or_terms(host_filter)
    value = String.downcase(Map.get(session, :upstream_host) || "")
    Enum.any?(terms, fn term -> String.contains?(value, String.downcase(term)) end)
  end

  defp session_connection_matches?(_session, nil), do: true
  defp session_connection_matches?(_session, ""), do: true

  defp session_connection_matches?(session, conn_id) do
    to_string(Map.get(session, :inbound_connection_id) || "") == conn_id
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
      |> assign(:ws_time_range, :custom)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)
      |> assign(:ws_page, 1)

    socket =
      if map_size(filter_errors) == 0 do
        load_websocket_data(socket)
      else
        socket
      end

    url_params =
      socket.assigns.ws_session_filters
      |> filters_to_url_params()
      |> Map.merge(%{
        "time_range" => "custom",
        "date_from" => picked_from,
        "date_to" => picked_to
      })

    notify_parent({:url_params_changed, url_params})

    {:noreply, socket}
  end

  defp apply_filters_immediately(socket, filters) do
    filter_errors =
      validate_ws_filters(filters)
      |> then(fn errors ->
        if socket.assigns.ws_time_range == :custom do
          FilterHelpers.validate_date_range_fields(
            errors,
            socket.assigns.date_from,
            socket.assigns.date_to
          )
        else
          errors
        end
      end)

    active_count = count_active_filters(filters)

    socket =
      socket
      |> assign(:ws_session_filters, filters)
      |> assign(:ws_session_active_filter_count, active_count)
      |> assign(:ws_page, 1)
      |> assign(:ws_session_filter_timer, nil)
      |> assign(:filter_errors, filter_errors)

    notify_parent({:url_params_changed, filters_with_time_range(filters, socket)})

    if map_size(filter_errors) == 0 do
      load_websocket_data(socket)
    else
      socket
    end
  end

  # A range picked leaves any earlier window the range's ‹ › stepped to.
  defp range_picked_params(socket) do
    socket.assigns.ws_session_filters
    |> filters_with_time_range(socket)
    |> Map.put("time_at", "")
  end

  defp filters_with_time_range(filters, socket) do
    time_range_str =
      case socket.assigns.ws_time_range do
        :custom -> "custom"
        n -> to_string(n)
      end

    filters_to_url_params(filters)
    |> Map.put("time_range", time_range_str)
    |> then(fn p ->
      if socket.assigns.ws_time_range == :custom do
        p
        |> Map.put("date_from", socket.assigns.date_from)
        |> Map.put("date_to", socket.assigns.date_to)
      else
        p
      end
    end)
  end

  defp count_active_filters(filters) do
    filters
    |> Enum.count(fn
      # "all" is default for status
      {"status", "all"} -> false
      {_key, value} -> value != nil and value != ""
    end)
  end

  defp filters_to_url_params(filters) do
    filters
    |> Enum.filter(fn
      {_key, ""} -> false
      {_key, nil} -> false
      {"status", "all"} -> false
      {key, _value} -> Map.has_key?(@url_keys, key)
    end)
    |> Map.new(fn {key, value} -> {Map.fetch!(@url_keys, key), value} end)
  end

  defp clearing_filter?(old_filters, new_filters) do
    # Check if any field went from having a value to being empty
    Enum.any?(old_filters, fn {key, old_value} ->
      new_value = Map.get(new_filters, key, "")
      old_value not in ["", nil, "all"] and new_value in ["", nil, "all"]
    end)
  end

  defp has_text_input_changes?(old_filters, new_filters) do
    old_filters["url"] != new_filters["url"] or
      old_filters["upstream_host"] != new_filters["upstream_host"] or
      old_filters["inbound_connection_id"] != new_filters["inbound_connection_id"]
  end

  defp validate_ws_filters(filters) do
    %{}
    |> validate_ws_uuid_field(filters, "inbound_connection_id", :inbound_connection_id)
  end

  defp validate_ws_uuid_field(errors, filters, key, atom_key) do
    case filters[key] do
      value when is_binary(value) and value != "" ->
        case QueryBuilder.validate_uuid_filter(value) do
          {:error, msg} -> Map.put(errors, atom_key, msg)
          :ok -> errors
        end

      _ ->
        errors
    end
  end

  defp notify_parent(msg) do
    send(self(), {:websocket_tab, msg})
  end

  defp put_time_range_params(params, socket) do
    time_range = socket.assigns.ws_time_range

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

  defp toggle_expand(row_id, socket) do
    expanded_rows = socket.assigns.expanded_rows

    expanded_rows =
      if MapSet.member?(expanded_rows, row_id) do
        MapSet.delete(expanded_rows, row_id)
      else
        MapSet.put(expanded_rows, row_id)
      end

    RowExpansion.notify(@expanded_param, expanded_rows)

    socket =
      socket
      # What was peeked at in the row goes with its panel.
      |> MaskingReveal.forget_row(row_id)
      |> redraw_row(row_id)

    {:noreply, assign(socket, :expanded_rows, expanded_rows)}
  end

  # Data loading functions

  @list %{
    stream: :websocket_sessions,
    page: :ws_page,
    empty: [ws_sessions_empty: true, ws_row_ids: [], loaded_rows: [], expanded_rows: MapSet.new()]
  }

  defp load_websocket_data(socket) do
    # This read answers the tab, so a first read still due is not needed.
    socket = InitialLoad.forget(socket)
    filters = socket.assigns[:ws_session_filters] || %{}
    page = socket.assigns[:ws_page] || 1
    Offline.load(socket, @list, filters, page, &read_websocket_data/1)
  end

  defp read_websocket_data(socket) do
    # The viewer asked for a page of rows: their permission is read again,
    # and the rows are drawn masked, whatever was peeked at in the rows they
    # replace.
    socket =
      socket
      |> MaskingReveal.refresh_component("WebSocketTab")
      |> MaskingReveal.forget_all()

    tenant_id = socket.assigns.tenant_id

    if tenant_id do
      do_load_websocket_data(socket, tenant_id)
    else
      socket
    end
  end

  defp do_load_websocket_data(socket, tenant_id) do
    page = socket.assigns[:ws_page] || 1
    per_page = socket.assigns[:ws_per_page] || @page_size

    %{
      ws_time_range: ws_time_range,
      filters: filters,
      from_date: from_date,
      to_date: to_date,
      scan_capped_from: scan_capped_from,
      scan_cap_limit: scan_cap_limit
    } = session_window(socket, tenant_id)

    # Use from_date for backward compatibility with existing Ash query
    start_time =
      from_date ||
        DateTime.add(FrozenWindow.now(socket.assigns[:paused_at]), -5 * 60, :second)

    query = build_session_query(start_time, to_date, filters, page, per_page)

    {result, socket} =
      execute_session_query(query, tenant_id, socket.assigns.current_user, socket)

    {all_results, loaded?} = loaded_rows(result)
    {sessions, has_next_page} = PaginationHelpers.sentinel_pagination(all_results, per_page)

    count_last_page = fn ->
      last_page(session_list_query(start_time, to_date, filters), tenant_id, socket, per_page)
    end

    if last_page = last_page_if_past_end(sessions, page, loaded?, count_last_page) do
      socket |> assign(:ws_page, last_page) |> do_load_websocket_data(tenant_id)
    else
      finish_load(socket, sessions, has_next_page, %{
        page: page,
        per_page: per_page,
        ws_time_range: ws_time_range,
        tenant_id: tenant_id,
        from_date: from_date,
        to_date: to_date,
        filters: filters,
        scan_capped_from: scan_capped_from,
        scan_cap_limit: scan_cap_limit
      })
    end
  end

  # What a load reads: the tab's time range and filters as they are now, the
  # range's lower bound pulled forward by the scan cap when column filters
  # are active (to prevent slow scans). The list load and the statistics
  # tick both take their window from here, so they cannot disagree.
  defp session_window(socket, tenant_id) do
    ws_time_range = socket.assigns[:ws_time_range] || 60
    filters = socket.assigns[:ws_session_filters] || %{}
    timezone = socket.assigns[:timezone] || "UTC"

    {from_date, to_date} = resolve_ws_date_range(ws_time_range, socket, timezone)

    {from_date, scan_capped_from, scan_cap_limit} =
      ScanCap.maybe_tighten_date_range(
        from_date,
        to_date,
        [
          table: "websocket_sessions",
          active_filter_count: count_active_filters(filters)
        ],
        tenant_id
      )

    %{
      ws_time_range: ws_time_range,
      filters: filters,
      from_date: from_date,
      to_date: to_date,
      scan_capped_from: scan_capped_from,
      scan_cap_limit: scan_cap_limit
    }
  end

  # A failed read shows an empty table; it must not be mistaken for a page
  # past the end.
  defp loaded_rows({:ok, rows}), do: {rows, true}
  defp loaded_rows(:error), do: {[], false}

  # The page can come from the URL, so it may point past the end once rows
  # have aged out of the window or a link was shared. The list has no total
  # count, so only an empty page past the first pays for one, to find the
  # last page and show it rather than an empty table. nil means "stay".
  defp last_page_if_past_end([], page, true, count_last_page) when page > 1 do
    last_page = count_last_page.()
    if last_page && last_page < page, do: last_page
  end

  defp last_page_if_past_end(_rows, _page, _loaded?, _count_last_page), do: nil

  defp finish_load(socket, sessions, has_next_page, load) do
    %{
      page: page,
      per_page: per_page,
      ws_time_range: ws_time_range,
      tenant_id: tenant_id,
      from_date: from_date,
      to_date: to_date,
      filters: filters,
      scan_capped_from: scan_capped_from,
      scan_cap_limit: scan_cap_limit
    } = load

    Logger.info(
      "[WebSocket Tab] Loading #{length(sessions)} sessions (page #{page}, #{per_page} per page, time_range: #{inspect(ws_time_range)}) for tenant #{tenant_id}"
    )

    Logger.debug("WebSocket sessions: #{inspect(Enum.map(sessions, & &1.session_id))}")

    # The upgrade request's headers and query params are masked for display
    # here, once, so the stream and `loaded_rows` (reused on expansion) both
    # carry the masked form.
    sessions =
      Enum.map(sessions, &DataMasker.mask_session_for_display(&1, socket.assigns.tenant_id))

    # Calculate statistics using database aggregation (efficient - no need to load all sessions)
    stats_read =
      StatsRefresh.timed(fn ->
        {:ok, calculate_stats_from_db(tenant_id, from_date, to_date, filters)}
      end)

    # ALWAYS reset the stream
    socket
    |> assign(:loading, false)
    |> put_session_stats(stats_read)
    |> assign(:has_next_page, has_next_page)
    |> assign(:ws_sessions_empty, Enum.empty?(sessions))
    |> assign(:ws_window_to_id, to_date && UUIDv7.upper_bound(to_date))
    |> put_row_ids(Enum.map(sessions, &to_string(&1.id)))
    |> assign(:scan_capped_from, scan_capped_from)
    |> assign(:scan_capped_to, ScanCap.searched_to(to_date))
    |> assign(:scan_cap_limit, scan_cap_limit)
    |> stream(:websocket_sessions, sessions, reset: true)
    |> sync_expanded_rows(sessions)
  end

  # Every statistics read records when it finished and how long it took,
  # whether it came with a list load or from the stats tick. A tick read
  # that failed keeps the statistics on screen.
  defp put_session_stats(socket, {result, finished_at, duration_ms}) do
    socket =
      case result do
        {:ok, stats} -> assign(socket, :ws_stats, stats)
        :error -> socket
      end

    socket
    |> assign(:ws_stats_read_at, finished_at)
    |> assign(:ws_stats_read_ms, duration_ms)
  end

  # The re-read on the parent's stats tick (every 5s while this tab is the
  # active one and the browser tab is visible): the statistics, and nothing
  # else, are read again once StatsRefresh.due?/3 finds them old enough, over
  # the window a list load would use now. Not while paused, when the window
  # is frozen and the statistics cannot change.
  defp refresh_session_stats(
         %{assigns: %{initialized: true, paused: false}} = socket,
         now_ms
       ) do
    assigns = socket.assigns

    if assigns.tenant_id && map_size(assigns.filter_errors) == 0 && not Offline.away?() &&
         StatsRefresh.due?(now_ms, assigns.ws_stats_read_at, assigns.ws_stats_read_ms) do
      tenant_id = assigns.tenant_id

      put_session_stats(
        socket,
        StatsRefresh.timed(fn -> reread_session_stats(socket, tenant_id) end)
      )
    else
      socket
    end
  end

  defp refresh_session_stats(socket, _now_ms), do: socket

  # A list load lets a database error take the page down with it; a read
  # nobody asked for must not. Only the database failing to answer is caught.
  defp reread_session_stats(socket, tenant_id) do
    window = session_window(socket, tenant_id)

    {:ok, calculate_stats_from_db(tenant_id, window.from_date, window.to_date, window.filters)}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.error(
        "[WebSocket Tab] Failed to re-read statistics for tenant #{tenant_id}: " <>
          Exception.message(error)
      )

      :error
  end

  # Keeps the expanded set (and the URL) to rows actually on this page, so a
  # filter change or page turn cannot leave stale ids behind. The page itself is
  # kept so toggling expansion can re-insert a row into the stream without
  # re-querying (stream rows do not re-render when an assign changes).
  defp sync_expanded_rows(socket, rows) do
    socket = assign(socket, :loaded_rows, rows)
    do_sync_expanded_rows(socket, rows)
  end

  defp do_sync_expanded_rows(socket, rows) do
    expanded = RowExpansion.prune(socket.assigns.expanded_rows, Enum.map(rows, & &1.id))
    publish_url_state(expanded, socket.assigns.ws_page)
    assign(socket, :expanded_rows, expanded)
  end

  # The expanded rows and the page travel in one message, through the parent's
  # plain-merge handler: `{:url_params_changed, ...}` strips every filter key
  # this tab owns unless the message repeats it, so the page cannot use it.
  defp publish_url_state(expanded_rows, page) do
    send(
      self(),
      {:row_expansion,
       {:expansion_changed,
        %{
          @expanded_param => RowExpansion.to_param(expanded_rows),
          @page_param => if(page > 1, do: to_string(page), else: "")
        }}}
    )
  end

  # While paused the anchor pins both ends, so a reload of the frozen view
  # cannot pull in sessions recorded after the pause.
  defp resolve_ws_date_range(:custom, socket, timezone) do
    paused_at = socket.assigns[:paused_at]

    :custom
    |> calculate_date_range(socket.assigns[:date_from], socket.assigns[:date_to], timezone)
    |> RangeLimit.window(:custom, socket.assigns.range_limit, timezone, paused_at)
    |> case do
      # Neither date reads: the last hour, as the other tabs.
      {nil, nil} -> FrozenWindow.relative_range(60, paused_at)
      range -> FrozenWindow.cap_range(range, paused_at)
    end
  end

  # The current window is left open above, so live sessions keep arriving; an
  # earlier one the range's ‹ › stepped back to is closed at both ends.
  defp resolve_ws_date_range(range, socket, timezone) do
    paused_at = socket.assigns[:paused_at]
    range = RangeLimit.range(range, socket.assigns.range_limit)

    case socket.assigns[:time_anchor] do
      nil ->
        now = FrozenWindow.now(paused_at)
        FrozenWindow.cap_range({Periods.range_from(range, timezone, now), nil}, paused_at)

      anchor ->
        DatetimeHelpers.window(range, nil, nil, timezone, paused_at, 60, anchor)
    end
  end

  # Fallback for expansion toggles on rows that are not in loaded_rows (i.e.
  # live-inserted rows). Same select shape as the list query; tenant-scoped
  # because the id comes straight from a client event.
  defp fetch_session_for_row(row_id, socket) do
    current_user = socket.assigns[:current_user]
    tenant_id = socket.assigns[:tenant_id]

    result =
      with {:ok, _uuid} <- Ecto.UUID.cast(row_id) do
        WebSocketSession
        |> Ash.Query.filter(id == ^row_id)
        |> Ash.Query.select(websocket_session_display_fields())
        |> Ash.Query.limit(1)
        |> Ash.read_one(actor: current_user, tenant: tenant_id)
      end

    case result do
      {:ok, %WebSocketSession{} = session} ->
        DataMasker.mask_session_for_display(session, socket.assigns.tenant_id)

      {:error, reason} ->
        Logger.error(
          "[WS Sessions] Failed to fetch session #{row_id} for expansion toggle: #{inspect(reason)}"
        )

        nil

      other ->
        Logger.debug("[WS Sessions] Row fetch for #{row_id} returned #{inspect(other)}")
        nil
    end
  end

  # The window selects sessions that were ALIVE during it, not sessions that
  # started in it. A WebSocket routinely outlives the selected range, and its id
  # (UUIDv7) encodes only the connect time, so an id floor on its own hides every
  # long-running session from the list while its messages keep streaming into the
  # messages tab. A session qualifies when it connected inside the window, is
  # still open, or closed inside it. The id ceiling stays: a session that
  # connected after the window ended never overlaps it.
  defp build_session_query(start_time, to_date, filters, page, per_page) do
    offset = (page - 1) * per_page

    start_time
    |> session_list_query(to_date, filters)
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.select(websocket_session_display_fields())
    |> Ash.Query.limit(per_page + 1)
    |> Ash.Query.offset(offset)
  end

  # The sessions the list reads, before it is sorted and paged. The last page
  # below counts over the same bounds.
  defp session_list_query(start_time, to_date, filters) do
    start_id = UUIDv7.from_datetime(start_time)
    start_naive = DateTime.to_naive(start_time)

    WebSocketSession
    |> Ash.Query.new()
    |> Ash.Query.filter(
      id >= ^start_id or is_nil(disconnected_at) or disconnected_at >= ^start_naive
    )
    |> then(fn query ->
      if to_date do
        to_id = UUIDv7.upper_bound(to_date)
        Ash.Query.filter(query, id <= ^to_id)
      else
        query
      end
    end)
    |> apply_session_filters(filters)
  end

  # The last page holding a session under the current filters and window, or
  # nil when the count fails (the page is then left as it is).
  defp last_page(query, tenant_id, socket, per_page) do
    case Ash.count(query, tenant: tenant_id, actor: socket.assigns.current_user, timeout: 5_000) do
      {:ok, count} ->
        max(ceil(count / per_page), 1)

      {:error, error} ->
        Logger.error("Failed to count WebSocket sessions for the last page: #{inspect(error)}")
        nil
    end
  end

  defp apply_session_filters(query, filters) do
    query
    |> apply_url_filter(filters["url"])
    |> apply_status_filter(filters["status"])
    |> apply_upstream_host_filter(filters["upstream_host"])
    |> apply_inbound_connection_id_filter(filters["inbound_connection_id"])
  end

  defp apply_url_filter(query, nil), do: query
  defp apply_url_filter(query, ""), do: query

  defp apply_url_filter(query, url) do
    QueryBuilder.apply_url_path_filter(
      query,
      QueryBuilder.parse_or_terms(url),
      Ash.Expr.ref(:upstream_url)
    )
  end

  defp apply_status_filter(query, nil), do: query
  defp apply_status_filter(query, ""), do: query
  defp apply_status_filter(query, "all"), do: query

  defp apply_status_filter(query, "active") do
    Ash.Query.filter(query, status in ["connecting", "connected"])
  end

  defp apply_status_filter(query, "disconnected") do
    Ash.Query.filter(query, status == "closed")
  end

  # Catch-all for invalid status values (e.g., HTTP status codes from other tabs)
  defp apply_status_filter(query, _invalid), do: query

  defp apply_upstream_host_filter(query, nil), do: query
  defp apply_upstream_host_filter(query, ""), do: query

  defp apply_upstream_host_filter(query, host_filter) do
    QueryBuilder.apply_or_ilike_filter(
      query,
      QueryBuilder.parse_or_terms(host_filter),
      :upstream_host
    )
  end

  defp apply_inbound_connection_id_filter(query, nil), do: query
  defp apply_inbound_connection_id_filter(query, ""), do: query

  defp apply_inbound_connection_id_filter(query, conn_id) do
    # Validate UUID format before filtering to avoid InvalidFilterValue errors
    case Ecto.UUID.cast(conn_id) do
      {:ok, _uuid} ->
        Ash.Query.filter(query, inbound_connection_id == ^conn_id)

      :error ->
        # Not a valid UUID — no rows can match; use a literal impossible filter.
        Ash.Query.filter(query, id == ^"00000000-0000-0000-0000-000000000000")
    end
  end

  defp execute_session_query(query, tenant_id, current_user, socket) do
    case Ash.read(query, tenant: tenant_id, actor: current_user, timeout: 5_000) do
      {:ok, results} ->
        {{:ok, results}, socket}

      {:error, %Ash.Error.Invalid{errors: errors} = reason} ->
        if Enum.any?(errors, &match?(%Ash.Error.Invalid.Timeout{}, &1)) do
          Logger.error("WebSocket sessions query timed out after 5s: #{inspect(reason)}")

          {:error,
           push_event(socket, "notification", %{
             type: "error",
             message:
               "WebSocket sessions query timed out. Try a shorter time range or fewer filters."
           })}
        else
          Logger.error("Failed to load WebSocket sessions: #{inspect(reason)}")

          {:error,
           push_event(socket, "notification", %{
             type: "error",
             message: "Failed to load WebSocket sessions. Please try again."
           })}
        end

      {:error, reason} ->
        Logger.error("Failed to load WebSocket sessions: #{inspect(reason)}")

        {:error,
         push_event(socket, "notification", %{
           type: "error",
           message: "Failed to load WebSocket sessions. Please try again."
         })}
    end
  end

  defp calculate_stats_from_db(tenant_id, from_date, to_date, filters) do
    # Convert tenant_id to binary UUID for Ecto
    {:ok, tenant_id_binary} = Ecto.UUID.dump(tenant_id)

    # Build base query with time range
    base_query =
      from ws in "websocket_sessions",
        where: ws.tenant_id == ^tenant_id_binary

    # Same overlap window as the list query in build_session_query/5: a session
    # counts when it connected inside the window, is still open, or closed inside
    # it. Bounding on the id alone would report 0 active sessions whenever every
    # open socket happened to connect before the window started.
    base_query =
      if from_date do
        from_id = UUIDv7.from_datetime(from_date)
        from_naive = DateTime.to_naive(from_date)

        from ws in base_query,
          where:
            ws.id >= type(^from_id, :binary_id) or is_nil(ws.disconnected_at) or
              ws.disconnected_at >= type(^from_naive, :naive_datetime_usec)
      else
        base_query
      end

    base_query =
      if to_date do
        to_id = UUIDv7.upper_bound(to_date)
        from ws in base_query, where: ws.id <= type(^to_id, :binary_id)
      else
        base_query
      end

    # Apply filters if any
    query = apply_session_filters_to_ecto_query(base_query, filters)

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

  # Must stay in step with `apply_session_filters/2`, which is the same set of
  # filters expressed as an Ash query for the list. When the two disagree the
  # Total Sessions stat contradicts the rows underneath it — which is what
  # happened while this pipeline was missing the inbound-connection filter.
  defp apply_session_filters_to_ecto_query(query, filters) do
    query
    |> filter_by_upstream_host(filters["upstream_host"])
    |> filter_by_session_status(filters["status"])
    |> filter_by_url(filters["url"])
    |> filter_by_inbound_connection_id(filters["inbound_connection_id"])
  end

  # Mirrors `apply_inbound_connection_id_filter/2`, including its treatment of
  # a value that is not a uuid: nothing can match it, so count nothing rather
  # than counting everything.
  defp filter_by_inbound_connection_id(query, conn_id)
       when is_binary(conn_id) and conn_id != "" do
    case Ecto.UUID.cast(conn_id) do
      {:ok, uuid} ->
        from ws in query, where: ws.inbound_connection_id == type(^uuid, :binary_id)

      :error ->
        from ws in query,
          where: ws.id == type(^"00000000-0000-0000-0000-000000000000", :binary_id)
    end
  end

  defp filter_by_inbound_connection_id(query, _), do: query

  defp filter_by_upstream_host(query, host) when is_binary(host) and host != "" do
    terms = QueryBuilder.parse_or_terms(host)

    case terms do
      [] ->
        query

      [single] ->
        pattern = "%#{QueryBuilder.escape_like_pattern(single)}%"
        from ws in query, where: ilike(ws.upstream_host, ^pattern)

      multiple ->
        conditions =
          Enum.map(multiple, fn term ->
            pattern = "%#{QueryBuilder.escape_like_pattern(term)}%"
            dynamic([ws], ilike(ws.upstream_host, ^pattern))
          end)

        combined =
          Enum.reduce(conditions, dynamic(false), fn cond, acc -> dynamic(^acc or ^cond) end)

        from ws in query, where: ^combined
    end
  end

  defp filter_by_upstream_host(query, _), do: query

  defp filter_by_session_status(query, "active") do
    from ws in query, where: ws.status in ["connecting", "connected"]
  end

  defp filter_by_session_status(query, "disconnected") do
    from ws in query, where: ws.status == "closed"
  end

  defp filter_by_session_status(query, status)
       when is_binary(status) and status != "" and status != "all" do
    from ws in query, where: ws.status == ^status
  end

  defp filter_by_session_status(query, _), do: query

  defp filter_by_url(query, url) when is_binary(url) and url != "" do
    terms = QueryBuilder.parse_or_terms(url)

    case terms do
      [] ->
        query

      [single] ->
        pattern = "%#{QueryBuilder.escape_like_pattern(single)}%"

        from ws in query,
          where: fragment("split_part(?, ?, 1) ILIKE ?", ws.upstream_url, ^"?", ^pattern)

      multiple ->
        conditions =
          Enum.map(multiple, fn term ->
            pattern = "%#{QueryBuilder.escape_like_pattern(term)}%"

            dynamic(
              [ws],
              fragment("split_part(?, ?, 1) ILIKE ?", ws.upstream_url, ^"?", ^pattern)
            )
          end)

        combined =
          Enum.reduce(conditions, dynamic(false), fn cond, acc -> dynamic(^acc or ^cond) end)

        from ws in query, where: ^combined
    end
  end

  defp filter_by_url(query, _), do: query

  defp calculate_date_range(:custom, date_from, date_to, timezone) do
    from_date = parse_datetime(date_from, timezone)
    to_date = parse_datetime(date_to, timezone)
    {from_date, to_date}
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

  # Field selection - only load fields needed for display
  defp websocket_session_display_fields do
    [
      :id,
      :session_id,
      :client_ip,
      :client_port,
      :upstream_url,
      :query_params,
      :upstream_host,
      :upstream_port,
      :protocol,
      :status,
      :connected_at,
      :disconnected_at,
      :messages_recording_skipped,
      :recording_stopped_reason,
      :instance_id,
      :bytes_sent,
      :bytes_received,
      :messages_sent,
      :messages_received,
      :close_code,
      :close_reason,
      :headers,
      :metadata,
      :inbound_connection_id
    ]
  end

  # Format helpers for template
end
