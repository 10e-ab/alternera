defmodule AlterneraWeb.ProxyMonitor.WebSocketMessagesTab do
  @moduledoc """
  LiveComponent for the WebSocket Messages tab in the Proxy Monitor.

  Displays WebSocket message data with filtering, pagination, and detailed view.

  This component owns its data, filters, sorting, and pagination - the parent only
  handles routing real-time updates and URL synchronization.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.NotificationHelpers, only: [notify_error: 2]
  require Logger
  require Ash.Query
  import Ash.Expr

  alias Alternera.MaskedSearch
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.WebSocketMessage
  alias Alternera.Search.QueryBuilder
  alias AlterneraWeb.JsonFormatter
  alias AlterneraWeb.Live.Shared.FrozenWindow
  alias AlterneraWeb.Live.Shared.MaskingReveal
  alias AlterneraWeb.Live.Shared.WebSocketMessageLoader
  alias AlterneraWeb.Periods
  alias AlterneraWeb.ProxyMonitor.PaginationHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.InitialLoad
  alias AlterneraWeb.ProxyMonitor.Shared.Offline
  alias AlterneraWeb.ProxyMonitor.Shared.RangeLimit
  alias AlterneraWeb.ProxyMonitor.Shared.RowExpansion
  alias AlterneraWeb.ProxyMonitor.Shared.ScanCap
  alias AlterneraWeb.ProxyMonitor.Shared.TabVisit

  # URL param carrying this tab's expanded rows (see RowExpansion).
  @expanded_param "websocket_messages_expanded"

  # URL param carrying the page, so a reload or a shared link lands on it.
  # Published with the expanded rows after every load, which is also where a
  # page past the end has been clamped; page 1 publishes "" (param dropped).
  # The parent also lists it among this tab's filter keys, so "View Messages"
  # on a session starts on page 1 too.
  @page_param "ws_messages_page"

  # The URL key each filter is written under, where it is not the filter's
  # own name. Every monitor tab shares one query string, and `url` and
  # `direction` are the HTTP tab's: an HTTP URL filter followed the user here
  # and hid every message, and an HTTP direction of `forward` left the list
  # alone but turned away every live message. The time range is the
  # monitor's, shared on purpose.
  @url_keys %{"url" => "msg_url", "direction" => "msg_direction"}

  # Rows per page. The only page size this tab has: there is no UI control
  # and no URL parameter for it, and FilterHelpers carries no default either,
  # so the tab and the parent LiveView cannot disagree.
  @page_size 20

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:time_anchor, nil)
     |> assign(:ws_message_filters, default_filters())
     |> assign(:ws_active_filter_count, 0)
     |> assign(:ws_messages_displayed_count, 0)
     |> assign(:has_next_page, false)
     |> assign(:ws_messages_page, 1)
     |> assign(:ws_messages_per_page, @page_size)
     |> assign(:new_ws_messages_count, 0)
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     |> assign(:paused, false)
     |> assign(:paused_at, nil)
     |> assign(:pending_updates, 0)
     |> assign(:ws_message_filter_timer, nil)
     |> assign(:ws_message_filter_ref, nil)
     |> assign(:loading, false)
     |> assign(:expanded_rows, MapSet.new())
     |> assign(:expanded_message_cache, %{})
     |> assign(:auto_pause_enabled, false)
     |> assign(:auto_paused, false)
     |> assign(:scan_capped_from, nil)
     |> assign(:scan_capped_to, nil)
     |> assign(:scan_cap_limit, nil)
     |> assign(:filter_errors, %{})
     |> stream(:ws_messages_stream, [])}
  end

  @impl true
  # The first page, after the connected mount's first render
  # (`Shared.InitialLoad`).
  def update(%{initial_load: true}, socket) do
    case InitialLoad.take(socket) do
      {:load, _arg, socket} -> {:ok, load_websocket_messages(socket)}
      {:skip, socket} -> {:ok, socket}
    end
  end

  def update(%{ws_message_batch: batch}, socket) do
    # Handle batched WebSocket message updates from parent
    socket = process_message_batch(socket, batch)
    {:ok, socket}
  end

  def update(%{apply_filters: filters, filter_ref: ref}, socket) do
    # Handle debounced filter application — ignore stale refs
    if ref == socket.assigns.ws_message_filter_ref do
      {:ok, apply_filters_immediately(socket, filters)}
    else
      {:ok, assign(socket, :loading, false)}
    end
  end

  def update(%{expand_row: row_id}, socket) do
    if Offline.away?() do
      {:ok, Offline.refuse_details(socket, row_id)}
    else
      expanded_rows = MapSet.put(socket.assigns.expanded_rows, row_id)
      RowExpansion.notify(@expanded_param, expanded_rows)

      {:ok, socket |> assign(:expanded_rows, expanded_rows) |> fetch_or_mark_expanded(row_id)}
    end
  end

  def update(%{collapse_row: row_id}, socket) do
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, row_id)
    RowExpansion.notify(@expanded_param, expanded_rows)

    socket =
      socket
      |> assign(:expanded_rows, expanded_rows)
      |> MaskingReveal.forget_row(row_id)
      |> force_restream_message(row_id)

    {:ok, socket}
  end

  # The parent sends the shared range with the window the range's ‹ ›
  # stepped to, and a custom range's dates when a step moved them. The
  # window rides in the filters as `time_at`, beside `time_range`.
  def update(%{set_time_range: :custom} = update, socket) do
    timezone = socket.assigns[:timezone] || "UTC"
    current_filters = Map.delete(socket.assigns.ws_message_filters, "time_at")

    existing_from =
      DatetimeHelpers.sent_or_kept(update[:set_date_from], current_filters["date_from"])

    existing_to = DatetimeHelpers.sent_or_kept(update[:set_date_to], current_filters["date_to"])

    # Only fill defaults when BOTH dates are empty — if one was intentionally cleared,
    # preserve the validation error state instead of refilling.
    {date_from, date_to} =
      if existing_from in ["", nil] and existing_to in ["", nil] do
        FilterHelpers.default_custom_date_range(existing_from, existing_to, timezone)
      else
        {existing_from, existing_to}
      end

    filter_errors =
      FilterHelpers.validate_date_range_fields(
        socket.assigns.filter_errors,
        date_from,
        date_to
      )

    filters =
      current_filters
      |> Map.put("time_range", "custom")
      |> Map.put("date_from", date_from)
      |> Map.put("date_to", date_to)

    socket =
      socket
      |> assign(:ws_message_filters, filters)
      |> assign(:time_anchor, nil)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)

    socket =
      if map_size(filter_errors) == 0 do
        socket
        |> assign(:ws_messages_page, 1)
        |> load_websocket_messages()
      else
        socket
      end

    {:ok, socket}
  end

  def update(%{set_time_range: time_range} = update, socket) do
    anchor = update[:set_time_anchor]

    filters =
      socket.assigns.ws_message_filters
      |> Map.put("time_range", to_string(time_range))
      |> put_time_at(anchor)
      |> Map.put("date_from", "")
      |> Map.put("date_to", "")

    {:ok,
     socket
     |> assign(:ws_message_filters, filters)
     |> assign(:time_anchor, anchor)
     |> assign(:ws_messages_page, 1)
     |> load_websocket_messages()}
  end

  def update(%{clear_filters: true}, socket) do
    {:ok, do_clear_ws_message_filters(socket)}
  end

  def update(%{refresh: true} = assigns, socket) do
    # The parent sends the current anchor with the refresh; on resume it is
    # already nil there while this component's own copy still says paused.
    socket = assign(socket, :paused_at, assigns[:paused_at])

    # Refresh data when tab becomes visible again (after being paused/hidden)
    # Only refresh if on page 1 - if user is browsing history (page > 1), don't disrupt them
    # Also don't refresh if user has expanded rows (they're looking at details)
    has_expanded = MapSet.size(socket.assigns.expanded_rows) > 0

    if socket.assigns.ws_messages_page == 1 and not has_expanded do
      {:ok, load_websocket_messages(socket)}
    else
      {:ok, socket}
    end
  end

  def update(assigns, socket) do
    {socket, reload?} = MaskingReveal.sync_component(socket, assigns)

    socket =
      socket
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:current_user, assigns[:current_user])
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:range_limit, assigns[:range_limit] || RangeLimit.default_minutes())
      |> assign(:filters_collapsed, Map.get(assigns, :filters_collapsed, true))
      # Parent tracks paused and pending_updates globally
      |> assign(:paused, assigns[:initial_paused] || false)
      |> assign(:paused_at, assigns[:paused_at])
      |> assign(:pending_updates, assigns[:pending_updates] || 0)
      # Auto-pause settings from parent
      |> assign(:auto_pause_enabled, assigns[:auto_pause_enabled] || false)
      |> assign(:auto_paused, assigns[:auto_paused] || false)
      |> maybe_initialize(assigns)
      |> reload_for_masking(reload?)

    {:ok, socket}
  end

  # The viewer lost the permission to look at masked values while rows on
  # screen were showing some. Stream rows do not re-render, so the page is
  # read again; the expanded rows are loaded again with it.
  defp reload_for_masking(socket, false), do: socket

  defp reload_for_masking(socket, true) do
    if map_size(socket.assigns.filter_errors) == 0 do
      load_websocket_messages(socket)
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
      initial_filters = assigns[:initial_ws_message_filters] || default_filters()
      initial_time_range = assigns[:initial_time_range] || 60
      initial_date_from = assigns[:initial_date_from] || ""
      initial_date_to = assigns[:initial_date_to] || ""

      timezone = assigns[:timezone] || "UTC"

      {initial_date_from, initial_date_to} =
        if initial_time_range == :custom do
          RangeLimit.default_dates(
            initial_date_from,
            initial_date_to,
            assigns[:range_limit],
            timezone,
            assigns[:paused_at]
          )
        else
          {initial_date_from, initial_date_to}
        end

      # Merge shared time_range into filters if not already set
      initial_anchor = assigns[:initial_time_anchor]

      filters_with_time_range =
        initial_filters
        |> Map.merge(%{
          "time_range" => to_string(initial_time_range),
          "date_from" => initial_date_from,
          "date_to" => initial_date_to
        })
        |> put_time_at(initial_anchor)

      initial_filter_errors =
        if initial_time_range == :custom do
          FilterHelpers.validate_date_range_fields(%{}, initial_date_from, initial_date_to)
        else
          %{}
        end

      socket
      |> assign(:initialized, true)
      # Restore expansion from the URL on first init only; from then on the
      # local set is authoritative and pushes changes back to the URL.
      |> assign(:expanded_rows, RowExpansion.parse(assigns[:initial_expanded]))
      |> assign(:ws_message_filters, filters_with_time_range)
      |> assign(:time_anchor, initial_anchor)
      |> assign(:ws_active_filter_count, count_active_filters(filters_with_time_range))
      |> assign(:date_from, initial_date_from)
      |> assign(:date_to, initial_date_to)
      |> assign(:filter_errors, initial_filter_errors)
      |> assign(:ws_messages_page, SafeParams.to_page(assigns[:initial_page]))
      |> then(fn socket ->
        if map_size(initial_filter_errors) == 0 do
          InitialLoad.start(socket)
        else
          socket
        end
      end)
    end
  end

  # Event handlers - component owns all event handling

  @impl true
  def handle_event("toggle_filters", _params, socket) do
    notify_parent({:toggle_filters, nil})
    {:noreply, socket}
  end

  def handle_event("update_ws_message_filters", params, socket) do
    incoming = incoming_ws_message_filters(params)

    filters = Map.merge(socket.assigns.ws_message_filters, incoming)

    # Cancel previous timer if it exists
    if socket.assigns[:ws_message_filter_timer] do
      Process.cancel_timer(socket.assigns.ws_message_filter_timer)
    end

    # Check if clearing a field (should apply immediately)
    is_clearing = clearing_filter?(socket.assigns.ws_message_filters, filters)

    # Check if a range was picked (should apply immediately). Picking one —
    # the one on show included, which the select names differently while
    # stepped back — leaves any earlier window the range's ‹ › stepped to.
    range_picked? = Map.has_key?(incoming, "time_range")
    time_range_changed = range_picked? and time_range_changed?(socket, filters)
    {filters, socket} = leave_stepped_window(range_picked?, filters, socket)

    # For text inputs, use debounce (unless clearing or time_range changed)
    should_debounce =
      has_text_input_changes?(socket.assigns.ws_message_filters, filters) and
        not is_clearing and not time_range_changed

    cond do
      # Switching to "custom" — fill defaults and show date inputs
      time_range_changed and filters["time_range"] == "custom" ->
        {:noreply, switch_to_custom_range(socket, filters)}

      should_debounce ->
        {:noreply, debounce_ws_message_filters(socket, filters)}

      true ->
        # Apply filters immediately for dropdowns, clearing, or time_range changes
        # Invalidate any pending debounce so a stale timer can't overwrite
        socket =
          socket
          |> assign(:ws_message_filter_ref, nil)
          |> apply_filters_immediately(filters)

        {:noreply, socket}
    end
  end

  def handle_event("clear_ws_message_filters", _params, socket) do
    {:noreply, do_clear_ws_message_filters(socket)}
  end

  def handle_event("ws_messages_page_change", %{"page" => page_str}, socket) do
    page = String.to_integer(page_str)

    socket =
      socket
      |> assign(:ws_messages_page, page)
      |> load_websocket_messages()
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

  def handle_event("refresh", _params, socket) do
    socket =
      socket
      |> assign(:ws_messages_page, 1)
      |> load_websocket_messages()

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
        |> load_websocket_messages()
      end

    # Notify parent to update StreamBuffer pause state
    send(self(), {:websocket_messages_pause_changed, new_paused})

    {:noreply, socket}
  end

  def handle_event("toggle_expand", %{"id" => row_id}, socket) do
    if Offline.away?() and not MapSet.member?(socket.assigns.expanded_rows, row_id) do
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

    case MaskingReveal.peek(socket, ref, "WebSocketMessagesTab") do
      {:ok, socket, _ref} ->
        {:noreply, socket}

      {:error, socket, message} ->
        {:noreply, socket |> reload_for_masking(had_peeked?) |> notify_error(message)}
    end
  end

  def handle_event("hide_masked_value", %{"row" => ref}, socket) do
    case MaskingReveal.hide(socket, ref, "WebSocketMessagesTab") do
      {:redraw, socket, %{row_id: row_id}} -> {:noreply, redraw_expanded_row(socket, row_id)}
      {socket, _ref} -> {:noreply, socket}
    end
  end

  # Fetches the raw payload instead of the page carrying a second copy of every
  # message body (see the same handler in HttpTab for the measurements).
  def handle_event("show_raw_body", params, socket) do
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]

    # The loader logs a failed read; the view then keeps the preview it has.
    payload =
      case WebSocketMessageLoader.fetch_payload(
             record_id,
             socket.assigns.tenant_id,
             payload_scope(socket, record_id)
           ) do
        {:ok, content} -> %{"body_id" => body_id, "is_prettified" => false, "content" => content}
        {:error, _reason} -> %{"body_id" => body_id, "is_prettified" => false}
      end

    {:noreply, push_event(socket, "update_body_display", payload)}
  end

  def handle_event("prettify_body", params, socket) do
    body_id = params["body_id"] || params["body-id"]

    socket =
      push_event(socket, "update_body_display", %{
        "body_id" => body_id,
        "is_prettified" => true
      })

    {:noreply, socket}
  end

  def handle_event("expand_nested_json", params, socket) do
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]
    tenant_id = socket.assigns.tenant_id

    # The hook in app.js reads `content` for the expanded view (the same key
    # SearchLive sends); the loader logs a failed read.
    with {:ok, payload} <-
           WebSocketMessageLoader.fetch_payload(
             record_id,
             tenant_id,
             payload_scope(socket, record_id)
           ),
         {:ok, expanded} <- prettify_with_nested(record_id, payload) do
      socket =
        push_event(socket, "update_body_display", %{
          "body_id" => body_id,
          "content" => expanded,
          "is_expanded" => true,
          "is_prettified" => true
        })

      {:noreply, socket}
    else
      {:error, _reason} -> {:noreply, socket}
    end
  end

  def handle_event("collapse_nested_json", params, socket) do
    body_id = params["body_id"] || params["body-id"]

    socket =
      push_event(socket, "update_body_display", %{
        "body_id" => body_id,
        "is_collapsed" => true
      })

    {:noreply, socket}
  end

  # Private functions

  # The button only shows on a JSON payload, so a payload that will not
  # prettify is a defect worth a line in the log.
  # "" is the option naming an earlier window the range's ‹ › stepped
  # back to: the range stays as it is.
  defp incoming_ws_message_filters(params) do
    case Map.get(params, "ws_message_filters", %{}) do
      %{"time_range" => ""} = incoming -> Map.delete(incoming, "time_range")
      incoming -> incoming
    end
  end

  defp time_range_changed?(socket, filters) do
    filters["time_range"] != socket.assigns.ws_message_filters["time_range"] or
      socket.assigns.time_anchor != nil
  end

  defp leave_stepped_window(true, filters, socket),
    do: {Map.delete(filters, "time_at"), assign(socket, :time_anchor, nil)}

  defp leave_stepped_window(false, filters, socket), do: {filters, socket}

  defp switch_to_custom_range(socket, filters) do
    timezone = socket.assigns[:timezone] || "UTC"

    {date_from, date_to} =
      FilterHelpers.default_custom_date_range(
        filters["date_from"],
        filters["date_to"],
        timezone
      )

    filters =
      filters
      |> Map.put("date_from", date_from)
      |> Map.put("date_to", date_to)

    notify_parent({:url_params_changed, Map.put(filters_to_url_params(filters), "time_at", "")})

    socket
    |> assign(:ws_message_filter_ref, nil)
    |> assign(:ws_message_filters, filters)
    |> assign(:date_from, date_from)
    |> assign(:date_to, date_to)
    |> assign(:filter_errors, %{})
    |> assign(:ws_message_filter_timer, nil)
  end

  # Debounce text inputs by 300ms for data loading, but run validation immediately
  # so errors appear as the user types without waiting for the debounce to fire.
  defp debounce_ws_message_filters(socket, filters) do
    filter_errors =
      validate_ws_message_filters(filters)
      |> then(fn errors ->
        if filters["time_range"] == "custom" do
          FilterHelpers.validate_date_range_fields(
            errors,
            filters["date_from"],
            filters["date_to"]
          )
        else
          errors
        end
      end)

    ref = make_ref()

    timer =
      Process.send_after(self(), {:apply_ws_message_filters, __MODULE__, filters, ref}, 300)

    socket
    |> assign(:ws_message_filters, filters)
    |> assign(:filter_errors, filter_errors)
    |> assign(:ws_message_filter_timer, timer)
    |> assign(:ws_message_filter_ref, ref)
    |> assign(:loading, true)
  end

  defp prettify_with_nested(record_id, payload) do
    case JsonFormatter.prettify_json_with_nested(payload, true) do
      {:ok, expanded} ->
        {:ok, expanded}

      :error ->
        Logger.warning("[WS Messages] Payload of message #{record_id} is not expandable JSON")
        {:error, :not_json}
    end
  end

  defp do_clear_ws_message_filters(socket) do
    # Preserve time range and date settings when clearing filters
    current = socket.assigns.ws_message_filters

    cleared_filters =
      default_filters()
      |> Map.put("time_range", current["time_range"] || "60")
      |> Map.put("date_from", current["date_from"] || "")
      |> Map.put("date_to", current["date_to"] || "")

    notify_parent(
      {:url_params_changed,
       %{
         "session_id" => "",
         "msg_url" => "",
         "msg_direction" => "",
         "message_type" => "",
         "payload" => "",
         "size_min" => "",
         "size_max" => ""
       }}
    )

    socket
    |> assign(:ws_message_filters, cleared_filters)
    |> assign(:ws_active_filter_count, 0)
    |> assign(:ws_messages_page, 1)
    |> assign(:filter_errors, %{})
    |> load_websocket_messages()
  end

  defp default_filters do
    %{
      "direction" => "all",
      "message_type" => "all",
      "session_id" => "",
      "url" => "",
      "payload" => "",
      "size_min" => "",
      "size_max" => "",
      "time_range" => "60",
      "date_from" => "",
      "date_to" => ""
    }
  end

  defp process_message_batch(socket, batch) do
    messages = for {:websocket_message_created, message} <- batch.messages, do: message

    cond do
      socket.assigns.paused ->
        update(socket, :pending_updates, &(&1 + length(messages)))

      # Only stream on page 1 - otherwise just count new messages
      socket.assigns.ws_messages_page != 1 ->
        update(socket, :new_ws_messages_count, &(&1 + length(messages)))

      true ->
        insert_newest(socket, messages)
    end
  end

  # Only the newest page's worth of a batch is inserted, oldest of them first
  # so the newest ends on top.
  #
  # A stream's `limit` is applied by the client: every insert is rendered and
  # sent, and the rows past the limit are dropped on arrival. A burst of 100
  # messages sent 100 rows (~124 KB) to show 20.
  #
  # The sort is not cosmetic. Messages are recorded in the relay processes in
  # parallel and a batch reaches here in no particular order, so inserting it
  # as it came kept whichever 20 happened to arrive last, in that order — a
  # burst showed a random sample of itself. The sort is by id, a UUIDv7,
  # because that is the order the page loads in (`sort(id: :desc)`). That
  # holds within one batch only: a later batch still goes in above the rows
  # on screen, even where it carries an older id. Messages are only ever
  # created, never updated in place, so a dropped one cannot be a row
  # already on screen.
  defp insert_newest(socket, messages) do
    # One window for the whole batch: `id_window/1` reads the clock, and every
    # message in a batch is judged against the same reload query anyway.
    window = id_window(socket)
    per_page = socket.assigns[:ws_messages_per_page] || @page_size

    messages
    |> Enum.filter(&live_message_passes_filters?(socket, &1, window))
    |> Enum.sort_by(& &1.id)
    |> Enum.take(-per_page)
    |> Enum.reduce(socket, fn message, acc ->
      row = WebSocketMessageLoader.prepare_row(message, socket.assigns.tenant_id)

      acc
      |> maybe_trim_expanded_state()
      |> stream_insert(:ws_messages_stream, row, at: 0, limit: per_page)
    end)
  end

  # A live message is matched in memory, so its payload preview is masked
  # first the way the SQL filter masks a stored one (MaskedSearch); the
  # message that is streamed is the one received. Only while a payload
  # filter is set.
  defp live_message_passes_filters?(socket, message, window) do
    filters = socket.assigns.ws_message_filters

    message =
      if filters["payload"] in [nil, ""] do
        message
      else
        MaskedSearch.mask_for_matching(message, MaskedSearch.config(socket.assigns.search_scope))
      end

    message_passes_filters?(message, filters, window)
  end

  # Must cover every filter the tab offers, or live messages bypass filters
  # the loaded table applies (see load_ws_messages/filter_by_*). New filter =
  # new clause here.
  defp message_passes_filters?(message, filters, window) do
    message_within_window?(message, window) and
      message_direction_matches?(message, filters["direction"]) and
      message_type_matches?(message, filters["message_type"]) and
      message_session_matches?(message, filters["session_id"]) and
      message_url_matches?(message, filters["url"]) and
      message_payload_matches?(message, filters["payload"]) and
      message_size_matches?(message, filters["size_min"], :>=) and
      message_size_matches?(message, filters["size_max"], :<=)
  end

  # The reload always bounds the scan by the tab's time range, on the UUIDv7
  # primary key rather than on `timestamp` (`filter_by_time_range/3` and
  # `filter_by_custom_date_range/4`). Without the same bound here a custom
  # range whose upper bound is in the past returned nothing from the database
  # while live messages kept filling the table.
  #
  # Both bounds are lowercase hex uuids, so comparing them as binaries orders
  # them the way Postgres orders the uuid column.
  defp message_within_window?(_message, nil), do: true

  defp message_within_window?(message, {from_id, to_id}) do
    id = message |> Map.get(:id) |> to_string() |> String.downcase()

    (is_nil(from_id) or id >= from_id) and (is_nil(to_id) or id <= to_id)
  end

  # The tab's time range as the UUIDv7 id bounds the reload query uses.
  # Derived on each use rather than cached: for a relative range the window
  # slides with the clock, so a stored copy would go stale and start hiding
  # messages. Computed once per batch, not once per message.
  defp id_window(socket) do
    filters = socket.assigns.ws_message_filters
    paused_at = socket.assigns[:paused_at]

    case range_window(filters, paused_at, socket.assigns.timezone) do
      :custom ->
        case calculate_date_range(
               :custom,
               filters["date_from"],
               filters["date_to"],
               socket.assigns.timezone
             ) do
          {%DateTime{} = from, %DateTime{} = to} ->
            {UUIDv7.from_datetime(from), UUIDv7.upper_bound(to)}

          # `filter_by_custom_date_range/4` leaves the query alone unless both
          # ends parse.
          _ ->
            nil
        end

      {from, to} ->
        {UUIDv7.from_datetime(from), to && UUIDv7.upper_bound(to)}

      nil ->
        nil
    end
  end

  defp message_url_matches?(_message, nil), do: true
  defp message_url_matches?(_message, ""), do: true

  defp message_url_matches?(message, url_filter) do
    # Mirrors the query's `apply_url_path_filter/3` OR-terms over
    # `session.upstream_url` — path only, the half the row renders.
    contains_any_term?(QueryBuilder.url_path(message_session_url(message)), url_filter)
  end

  defp message_session_url(%{session: %{upstream_url: url}}) when is_binary(url), do: url
  defp message_session_url(%{_cached_session_url: url}) when is_binary(url), do: url
  defp message_session_url(_message), do: ""

  defp message_payload_matches?(_message, nil), do: true
  defp message_payload_matches?(_message, ""), do: true

  defp message_payload_matches?(message, payload_filter) do
    # The query matches payload_text OR payload_preview, but a broadcast
    # carries only the preview — a hit that occurs beyond the preview cutoff
    # is therefore not visible until the next load. Filtering on what we have
    # is still far closer to the query than admitting everything.
    contains_any_term?(Map.get(message, :payload_preview) || "", payload_filter)
  end

  defp contains_any_term?(value, filter) do
    downcased = String.downcase(value)

    case QueryBuilder.parse_or_terms(filter) do
      [] -> true
      terms -> Enum.any?(terms, &String.contains?(downcased, String.downcase(&1)))
    end
  end

  defp message_size_matches?(_message, nil, _default_op), do: true
  defp message_size_matches?(_message, "", _default_op), do: true

  defp message_size_matches?(message, size_filter, default_op) do
    case parse_size_filter(size_filter, default_op) do
      {:ok, op, bytes} -> compare_size(Map.get(message, :payload_size), op, bytes)
      # An unparseable size is ignored by the query too
      :error -> true
    end
  end

  defp compare_size(nil, _op, _bytes), do: false
  defp compare_size(size, :>=, bytes), do: size >= bytes
  defp compare_size(size, :>, bytes), do: size > bytes
  defp compare_size(size, :<=, bytes), do: size <= bytes
  defp compare_size(size, :<, bytes), do: size < bytes
  defp compare_size(size, :==, bytes), do: size == bytes

  defp message_direction_matches?(_message, "all"), do: true
  defp message_direction_matches?(_message, nil), do: true
  defp message_direction_matches?(_message, ""), do: true

  defp message_direction_matches?(message, direction) do
    msg_direction = Map.get(message, :direction) || ""
    msg_direction == direction
  end

  defp message_type_matches?(_message, "all"), do: true
  defp message_type_matches?(_message, nil), do: true
  defp message_type_matches?(_message, ""), do: true

  defp message_type_matches?(message, msg_type) do
    message_type = Map.get(message, :message_type) || ""
    message_type == msg_type
  end

  defp message_session_matches?(_message, nil), do: true
  defp message_session_matches?(_message, ""), do: true

  defp message_session_matches?(message, session_filter) do
    session_id = Map.get(message, :session_id) || ""
    session_id_str = to_string(session_id)
    String.contains?(String.downcase(session_id_str), String.downcase(session_filter))
  end

  defp apply_filters_immediately(socket, picked_filters) do
    # The URL is sent the range as it was picked, so the page can say that it
    # shortened it; the tab shows and reads the shortened one.
    {filters, _limited} =
      RangeLimit.params(
        picked_filters,
        socket.assigns.range_limit,
        socket.assigns.timezone,
        socket.assigns[:paused_at]
      )

    filter_errors =
      validate_ws_message_filters(filters)
      |> then(fn errors ->
        if filters["time_range"] == "custom" do
          FilterHelpers.validate_date_range_fields(
            errors,
            filters["date_from"],
            filters["date_to"]
          )
        else
          errors
        end
      end)

    active_count = count_active_filters(filters)

    socket =
      socket
      |> assign(:ws_message_filters, filters)
      |> assign(:ws_active_filter_count, active_count)
      |> assign(:ws_messages_page, 1)
      |> assign(:ws_message_filter_timer, nil)
      |> assign(:filter_errors, filter_errors)

    socket =
      if map_size(filter_errors) == 0 do
        socket
        |> assign(:loading, true)
        |> load_websocket_messages()
      else
        socket
      end

    # A range picked has to say so: `time_at` is gone from the filters, and
    # the parent only drops an anchor it is told to.
    params = filters_to_url_params(picked_filters)
    params = if filters["time_at"], do: params, else: Map.put(params, "time_at", "")
    notify_parent({:url_params_changed, params})

    socket
  end

  defp validate_ws_message_filters(filters) do
    %{}
    |> validate_ws_uuid_field(:session_id, filters["session_id"])
    |> validate_ws_size_field(:size_min, filters["size_min"])
    |> validate_ws_size_field(:size_max, filters["size_max"])
  end

  defp validate_ws_uuid_field(errors, _key, value) when value in [nil, ""], do: errors

  defp validate_ws_uuid_field(errors, key, value) do
    case QueryBuilder.validate_uuid_filter(value) do
      :ok -> errors
      {:error, msg} -> Map.put(errors, key, msg)
    end
  end

  defp validate_ws_size_field(errors, _key, value) when value in [nil, ""], do: errors

  defp validate_ws_size_field(errors, key, value) do
    case QueryBuilder.validate_size_filter(value) do
      :ok -> errors
      {:error, msg} -> Map.put(errors, key, msg)
    end
  end

  defp count_active_filters(filters) do
    filters
    |> Enum.count(fn
      {"direction", "all"} -> false
      {"message_type", "all"} -> false
      {"time_range", _} -> false
      {"time_at", _} -> false
      {"date_from", ""} -> false
      {"date_to", ""} -> false
      {_key, value} -> value != nil and value != ""
    end)
  end

  defp filters_to_url_params(filters) do
    filters
    |> Enum.filter(fn
      {_key, ""} -> false
      {_key, nil} -> false
      {"direction", "all"} -> false
      {"message_type", "all"} -> false
      {_key, _value} -> true
    end)
    |> Map.new(fn {key, value} -> {Map.get(@url_keys, key, key), value} end)
  end

  defp clearing_filter?(old_filters, new_filters) do
    # Check if any field went from having a value to being empty
    Enum.any?(old_filters, fn {key, old_value} ->
      new_value = Map.get(new_filters, key, "")
      old_value not in ["", nil, "all"] and new_value in ["", nil, "all"]
    end)
  end

  defp has_text_input_changes?(old_filters, new_filters) do
    old_filters["session_id"] != new_filters["session_id"] or
      old_filters["url"] != new_filters["url"] or
      old_filters["payload"] != new_filters["payload"] or
      old_filters["size_min"] != new_filters["size_min"] or
      old_filters["size_max"] != new_filters["size_max"]
  end

  defp notify_parent(msg) do
    send(self(), {:websocket_messages_tab, msg})
  end

  defp toggle_expand(row_id, socket) do
    expanded_rows = socket.assigns.expanded_rows
    is_expanding = not MapSet.member?(expanded_rows, row_id)
    Logger.debug("[WS Messages] toggle_expand: id=#{row_id}, expanding=#{is_expanding}")

    updated_rows =
      if is_expanding do
        MapSet.put(expanded_rows, row_id)
      else
        MapSet.delete(expanded_rows, row_id)
      end

    socket = assign(socket, :expanded_rows, updated_rows)
    RowExpansion.notify(@expanded_param, updated_rows)

    # When expanding, fetch full details from database
    # When collapsing, re-insert into stream to force DOM update
    socket =
      if is_expanding do
        fetch_or_mark_expanded(socket, row_id)
      else
        # What was peeked at in the row goes with its panel.
        socket
        |> MaskingReveal.forget_row(row_id)
        |> force_restream_message(row_id)
      end

    # Auto-pause when expanding rows if enabled
    if socket.assigns.auto_pause_enabled do
      cond do
        is_expanding and not socket.assigns.paused ->
          send(self(), {:websocket_messages_tab, {:auto_pause_on_expand, true}})

        not is_expanding and socket.assigns.auto_paused and MapSet.size(updated_rows) == 0 ->
          send(self(), {:websocket_messages_tab, {:auto_pause_on_expand, false}})

        true ->
          :ok
      end
    end

    {:noreply, socket}
  end

  # Data loading functions

  @list %{
    stream: :ws_messages_stream,
    page: :ws_messages_page,
    empty: [
      ws_messages_displayed_count: 0,
      expanded_rows: MapSet.new(),
      expanded_message_cache: %{}
    ]
  }

  defp load_websocket_messages(socket) do
    # This read answers the tab, so a first read still due is not needed.
    socket = InitialLoad.forget(socket)
    filters = Map.drop(socket.assigns[:ws_message_filters] || %{}, ~w(time_range time_at))
    page = socket.assigns[:ws_messages_page] || 1

    case Offline.load(socket, @list, filters, page, &read_websocket_messages/1) do
      %{assigns: %{left_out: true}} = socket ->
        # A page turn has closed the rows that are still open on the screen.
        open = MapSet.new(Map.keys(socket.assigns.expanded_message_cache))
        update(socket, :expanded_rows, &MapSet.union(&1, open))

      socket ->
        socket
    end
  end

  defp read_websocket_messages(socket) do
    # The viewer asked for a page of rows: their permission is read again
    # before the query is built and the rows are masked.
    socket =
      socket
      |> MaskingReveal.refresh_component("WebSocketMessagesTab")
      |> MaskingReveal.forget_all()

    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    if tenant_id do
      do_load_websocket_messages(socket, tenant_id, current_user)
    else
      Logger.warning("No tenant_id available for loading WebSocket messages")
      socket
    end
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

  # The paginated read; a failure logs, tells the user, and yields `:error`
  # with the socket carrying the notification.
  defp read_messages(socket, query, current_user, tenant_id) do
    case Ash.read(query, actor: current_user, tenant: tenant_id, timeout: 5_000) do
      {:ok, results} ->
        {{:ok, results}, socket}

      {:error, %Ash.Error.Invalid{errors: errors} = reason} ->
        if Enum.any?(errors, &match?(%Ash.Error.Invalid.Timeout{}, &1)) do
          Logger.error("WebSocket messages query timed out after 5s: #{inspect(reason)}")

          {:error,
           push_event(socket, "notification", %{
             type: "error",
             message:
               "WebSocket messages query timed out. Try a shorter time range or fewer filters."
           })}
        else
          Logger.error("Failed to load WebSocket messages: #{inspect(reason)}")

          {:error,
           push_event(socket, "notification", %{
             type: "error",
             message: "Failed to load WebSocket messages. Please try again."
           })}
        end

      {:error, reason} ->
        Logger.error("Failed to load WebSocket messages: #{inspect(reason)}")

        {:error,
         push_event(socket, "notification", %{
           type: "error",
           message: "Failed to load WebSocket messages. Please try again."
         })}
    end
  end

  defp do_load_websocket_messages(socket, tenant_id, current_user) do
    filters = socket.assigns[:ws_message_filters] || default_filters()
    page = socket.assigns[:ws_messages_page] || 1
    per_page = @page_size
    timezone = socket.assigns[:timezone] || "UTC"

    # Get time range from filters
    {cutoff, to_date, time_range_desc} = calculate_time_cutoff(filters, socket, timezone)

    # When column filters are active, cap the scan window to prevent slow scans
    {cutoff, scan_capped_from, scan_cap_limit} =
      ScanCap.maybe_tighten_date_range(
        cutoff,
        to_date,
        [
          table: "websocket_messages",
          active_filter_count: count_active_filters(filters)
        ],
        tenant_id
      )

    # Calculate offset for pagination
    offset = (page - 1) * per_page

    list_query =
      WebSocketMessage
      |> Ash.Query.filter(id >= ^UUIDv7.from_datetime(cutoff))
      |> FrozenWindow.apply_ceiling(socket.assigns[:paused_at])
      |> apply_message_filters(
        filters,
        timezone,
        socket.assigns[:paused_at],
        socket.assigns.search_scope
      )

    # Build paginated query with per_page + 1 (sentinel pattern - no COUNT query needed)
    query =
      list_query
      |> Ash.Query.sort(id: :desc)
      |> Ash.Query.limit(per_page + 1)
      |> Ash.Query.offset(offset)
      |> Ash.Query.select(WebSocketMessageLoader.base_fields())
      |> Ash.Query.load(session: WebSocketMessageLoader.session_row_fields())

    {result, socket} = read_messages(socket, query, current_user, tenant_id)

    {all_results, loaded?} = loaded_rows(result)
    {messages, has_next_page} = PaginationHelpers.sentinel_pagination(all_results, per_page)
    count_last_page = fn -> last_page(list_query, current_user, tenant_id, per_page) end

    if last_page = last_page_if_past_end(messages, page, loaded?, count_last_page) do
      socket
      |> assign(:ws_messages_page, last_page)
      |> do_load_websocket_messages(tenant_id, current_user)
    else
      finish_load(socket, messages, has_next_page, %{
        page: page,
        per_page: per_page,
        tenant_id: tenant_id,
        current_user: current_user,
        time_range_desc: time_range_desc,
        scan_capped_from: scan_capped_from,
        scan_capped_to: ScanCap.searched_to(to_date),
        scan_cap_limit: scan_cap_limit
      })
    end
  end

  # The last page holding a message under the current filters and window, or
  # nil when the count fails (the page is then left as it is).
  defp last_page(query, current_user, tenant_id, per_page) do
    case Ash.count(query, actor: current_user, tenant: tenant_id, timeout: 5_000) do
      {:ok, count} ->
        max(ceil(count / per_page), 1)

      {:error, error} ->
        Logger.error("Failed to count WebSocket messages for the last page: #{inspect(error)}")
        nil
    end
  end

  defp finish_load(socket, messages, has_next_page, load) do
    %{
      page: page,
      per_page: per_page,
      tenant_id: tenant_id,
      current_user: current_user,
      time_range_desc: time_range_desc,
      scan_capped_from: scan_capped_from,
      scan_cap_limit: scan_cap_limit
    } = load

    displayed_count = length(messages)

    Logger.info(
      "[WS Messages] Found #{displayed_count} messages for tenant #{tenant_id} within last #{time_range_desc} (page #{page})"
    )

    # If no messages, return empty result
    if displayed_count == 0 do
      socket
      |> assign(:loading, false)
      |> assign(:has_next_page, false)
      |> assign(:ws_messages_displayed_count, 0)
      |> assign(:ws_messages_per_page, per_page)
      |> assign(:expanded_message_cache, %{})
      |> assign(:scan_capped_from, scan_capped_from)
      |> assign(:scan_capped_to, load.scan_capped_to)
      |> assign(:scan_cap_limit, scan_cap_limit)
      |> stream(:ws_messages_stream, [], reset: true)
      |> sync_expanded_rows([])
    else
      # Cache session URLs on each message for resilient display, and mask
      # the payload for this tenant.
      messages = Enum.map(messages, &WebSocketMessageLoader.prepare_row(&1, tenant_id))

      # Enrich any already-expanded messages and clean stale expanded IDs.
      # The enriched rows also repopulate expanded_message_cache — collapse
      # re-renders rows from that cache, so resetting it while expanded_rows
      # survives would leave the panels impossible to close.
      {messages, cleaned_expanded_rows, expanded_cache} =
        enrich_expanded_messages(
          messages,
          socket.assigns.expanded_rows,
          current_user,
          socket
        )

      socket
      |> assign(:loading, false)
      |> assign(:has_next_page, has_next_page)
      |> assign(:ws_messages_displayed_count, displayed_count)
      |> assign(:ws_messages_per_page, per_page)
      |> assign(:expanded_rows, cleaned_expanded_rows)
      |> assign(:expanded_message_cache, expanded_cache)
      |> assign(:scan_capped_from, scan_capped_from)
      |> assign(:scan_capped_to, load.scan_capped_to)
      |> assign(:scan_cap_limit, scan_cap_limit)
      |> stream(:ws_messages_stream, messages, reset: true)
      |> sync_expanded_rows(messages)
    end
  end

  # Keeps the expanded set (and the URL) to rows actually on this page, so a
  # filter change or page turn cannot leave stale ids behind. Cached expanded
  # details are pruned alongside so memory follows the URL.
  #
  # The page travels in the same message, through the parent's plain-merge
  # handler: `{:url_params_changed, ...}` strips every filter key this tab
  # owns unless the message repeats it, so the page cannot use it.
  defp sync_expanded_rows(socket, rows) do
    expanded = RowExpansion.prune(socket.assigns.expanded_rows, Enum.map(rows, & &1.id))
    page = socket.assigns.ws_messages_page

    send(
      self(),
      {:row_expansion,
       {:expansion_changed,
        %{
          @expanded_param => RowExpansion.to_param(expanded),
          @page_param => if(page > 1, do: to_string(page), else: "")
        }}}
    )

    socket
    |> assign(:expanded_rows, expanded)
    |> update(:expanded_message_cache, &Map.take(&1, MapSet.to_list(expanded)))
  end

  # The window's start, its end — which the scan cap counts back from, `nil`
  # while the window runs up to now — and its name in the log. `now` is the
  # pause anchor while frozen, so the lower bound stops sliding; the query
  # closes its own upper bound (FrozenWindow.apply_ceiling/2).
  defp calculate_time_cutoff(filters, socket, timezone) do
    paused_at = socket.assigns[:paused_at]
    now = FrozenWindow.now(paused_at)

    case filters["time_range"] do
      "custom" ->
        date_from = filters["date_from"] || socket.assigns[:date_from]
        date_to = filters["date_to"] || socket.assigns[:date_to]

        {from_date, to_date} =
          :custom
          |> calculate_date_range(date_from, date_to, timezone)
          |> RangeLimit.window(:custom, socket.assigns.range_limit, timezone, paused_at)

        from_date = from_date || DateTime.add(now, -5 * 60, :second)
        {from_date, FrozenWindow.cap(to_date, paused_at), "custom"}

      time_range when is_binary(time_range) and time_range != "" ->
        {from, to} = range_window(filters, paused_at, timezone)
        {from, FrozenWindow.cap(to, paused_at), time_range}

      _ ->
        minutes = 1440
        from = DateTime.add(now, -minutes * 60, :second)
        {from, FrozenWindow.cap(nil, paused_at), "#{minutes} minutes (default)"}
    end
  rescue
    _ ->
      now = FrozenWindow.now(socket.assigns[:paused_at])
      {DateTime.add(now, -1440 * 60, :second), nil, "1440 minutes (default)"}
  end

  # `search_scope` is what the payload filter matches under: the tenant (the
  # masked form, unless it allows filtering on masked data) or `:unmasked`
  # for a viewer who may see the recorded values.
  defp apply_message_filters(query, filters, timezone, paused_at, search_scope) do
    query
    |> filter_by_session_id(filters["session_id"])
    |> filter_by_url(filters["url"])
    |> filter_by_direction(filters["direction"])
    |> filter_by_message_type(filters["message_type"])
    |> filter_by_window(filters, paused_at, timezone)
    |> filter_by_custom_date_range(filters["date_from"], filters["date_to"], timezone)
    |> filter_by_payload(filters["payload"], MaskedSearch.config(search_scope))
    |> filter_by_size(filters["size_min"], filters["size_max"])
  end

  defp filter_by_session_id(query, search_id) when is_binary(search_id) and search_id != "" do
    escaped_id = QueryBuilder.escape_like_pattern(search_id)
    Ash.Query.filter(query, fragment("?::text LIKE ?", session_id, ^"%#{escaped_id}%"))
  end

  defp filter_by_session_id(query, _), do: query

  defp filter_by_url(query, url_search) when is_binary(url_search) and url_search != "" do
    QueryBuilder.apply_url_path_filter(
      query,
      QueryBuilder.parse_or_terms(url_search),
      Ash.Expr.ref([:session], :upstream_url)
    )
  end

  defp filter_by_url(query, _), do: query

  defp filter_by_direction(query, direction)
       when direction in ["client_to_server", "server_to_client"] do
    Ash.Query.filter(query, direction == ^direction)
  end

  defp filter_by_direction(query, _), do: query

  defp filter_by_message_type(query, "all"), do: query

  defp filter_by_message_type(query, message_type)
       when is_binary(message_type) and message_type != "" do
    Ash.Query.filter(query, message_type == ^message_type)
  end

  defp filter_by_message_type(query, _), do: query

  # The range's window on the id: from its start, and up to its end when it
  # has one — an earlier window the range's ‹ › stepped back to. A custom
  # range is `filter_by_custom_date_range/4`'s.
  defp filter_by_window(query, filters, paused_at, timezone) do
    case range_window(filters, paused_at, timezone) do
      {from, to} ->
        query
        |> Ash.Query.filter(id >= ^UUIDv7.from_datetime(from))
        |> then(&if(to, do: Ash.Query.filter(&1, id <= ^UUIDv7.upper_bound(to)), else: &1))

      _custom_or_none ->
        query
    end
  end

  # The window the filters' range covers, as `{from, to}`, `to` being `nil`
  # while it runs up to now; `:custom` for a custom range, `nil` for none.
  # Minutes, Today and the other periods, and an earlier window the range's
  # ‹ › stepped back to (`time_at`) — see `AlterneraWeb.Periods`.
  defp range_window(filters, paused_at, timezone) do
    case DatetimeHelpers.parse_time_range(filters["time_range"], nil) do
      nil ->
        nil

      :custom ->
        :custom

      range ->
        case Periods.parse_anchor(range, filters["time_at"], timezone) do
          nil ->
            {Periods.range_from(range, timezone, FrozenWindow.now(paused_at)), nil}

          anchor ->
            DatetimeHelpers.window(range, nil, nil, timezone, paused_at, 1440, anchor)
        end
    end
  end

  defp put_time_at(filters, nil), do: Map.delete(filters, "time_at")
  defp put_time_at(filters, anchor), do: Map.put(filters, "time_at", Periods.to_param(anchor))

  defp filter_by_custom_date_range(query, date_from, date_to, timezone)
       when is_binary(date_from) and date_from != "" and is_binary(date_to) and date_to != "" do
    {from_date, to_date} = calculate_date_range(:custom, date_from, date_to, timezone)

    if from_date && to_date do
      from_id = UUIDv7.from_datetime(from_date)
      to_id = UUIDv7.upper_bound(to_date)
      Ash.Query.filter(query, id >= ^from_id and id <= ^to_id)
    else
      query
    end
  end

  defp filter_by_custom_date_range(query, _, _, _), do: query

  # Filters on payload_text (full stored payload) so large payloads are searchable.
  # Falls back to payload_preview only when payload_text is nil (binary-only messages).
  # Supports OR terms separated by |.
  # `masked` (MaskedSearch.config/1) strips the tenant's masked spans from
  # both columns before matching, so a payload search cannot confirm a value
  # the row shows as masked.
  defp filter_by_payload(query, payload_search, masked)
       when is_binary(payload_search) and payload_search != "" do
    case QueryBuilder.parse_or_terms(payload_search) do
      [] ->
        query

      [first | rest] ->
        condition =
          Enum.reduce(rest, payload_ilike(masked, first), fn term, acc ->
            expr(^acc or ^payload_ilike(masked, term))
          end)

        Ash.Query.filter(query, ^condition)
    end
  end

  defp filter_by_payload(query, _, _masked), do: query

  defp payload_ilike(masked, term) do
    p = "%#{QueryBuilder.escape_like_pattern(term)}%"

    expr(
      ^MaskedSearch.ash_body_ilike(masked, Ash.Expr.ref(:payload_text), p) or
        ^MaskedSearch.ash_body_ilike(masked, Ash.Expr.ref(:payload_preview), p)
    )
  end

  defp filter_by_size(query, size_min, size_max) do
    query
    |> apply_size_min_filter(size_min)
    |> apply_size_max_filter(size_max)
  end

  defp apply_size_min_filter(query, size_min) when is_binary(size_min) and size_min != "" do
    case parse_size_filter(size_min, :>=) do
      {:ok, op, bytes} -> apply_size_comparison(query, op, bytes)
      :error -> query
    end
  end

  defp apply_size_min_filter(query, _), do: query

  defp apply_size_max_filter(query, size_max) when is_binary(size_max) and size_max != "" do
    case parse_size_filter(size_max, :<=) do
      {:ok, op, bytes} -> apply_size_comparison(query, op, bytes)
      :error -> query
    end
  end

  defp apply_size_max_filter(query, _), do: query

  defp parse_size_filter(size_str, default_op) do
    regex = ~r/^([<>]=?|=?)?\s*(\d+(?:\.\d+)?)\s*(B|KB|MB|GB)?$/i

    case Regex.run(regex, String.trim(size_str)) do
      [_ | _] = match ->
        operator = Enum.at(match, 1, "")
        number = Enum.at(match, 2, "")
        unit = Enum.at(match, 3, "")

        case Float.parse(number) do
          {num, _} ->
            multiplier = unit_to_bytes(String.upcase(if(unit == "", do: "B", else: unit)))
            size_bytes = round(num * multiplier)
            op = if(operator == "", do: default_op, else: parse_operator(operator))
            {:ok, op, size_bytes}

          :error ->
            :error
        end

      _ ->
        :error
    end
  end

  defp unit_to_bytes("B"), do: 1
  defp unit_to_bytes("KB"), do: 1024
  defp unit_to_bytes("MB"), do: 1024 * 1024
  defp unit_to_bytes("GB"), do: 1024 * 1024 * 1024
  defp unit_to_bytes(_), do: 1

  defp parse_operator(">="), do: :>=
  defp parse_operator(">"), do: :>
  defp parse_operator("<="), do: :<=
  defp parse_operator("<"), do: :<
  defp parse_operator("="), do: :==
  defp parse_operator(""), do: :>=
  defp parse_operator(nil), do: :>=

  defp apply_size_comparison(query, :>=, bytes),
    do: Ash.Query.filter(query, payload_size >= ^bytes)

  defp apply_size_comparison(query, :>, bytes), do: Ash.Query.filter(query, payload_size > ^bytes)

  defp apply_size_comparison(query, :<=, bytes),
    do: Ash.Query.filter(query, payload_size <= ^bytes)

  defp apply_size_comparison(query, :<, bytes), do: Ash.Query.filter(query, payload_size < ^bytes)

  defp apply_size_comparison(query, :==, bytes),
    do: Ash.Query.filter(query, payload_size == ^bytes)

  # Date range calculation helpers
  defp calculate_date_range(:custom, date_from, date_to, timezone) do
    from_date = parse_datetime(date_from, timezone)
    to_date = parse_datetime(date_to, timezone)
    {from_date, to_date}
  end

  defp parse_datetime("", _timezone), do: nil
  defp parse_datetime(nil, _timezone), do: nil

  defp parse_datetime(datetime_str, timezone) do
    naive_result =
      case NaiveDateTime.from_iso8601(datetime_str) do
        {:ok, _} = result -> result
        _ -> NaiveDateTime.from_iso8601(datetime_str <> ":00")
      end

    case naive_result do
      {:ok, naive_dt} ->
        case DateTime.from_naive(naive_dt, timezone) do
          {:ok, dt} -> DateTime.shift_zone!(dt, "Etc/UTC")
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # Clear stale expanded state when it grows beyond the visible stream.
  defp maybe_trim_expanded_state(socket) do
    if MapSet.size(socket.assigns.expanded_rows) > @page_size do
      # Re-render cached expanded rows collapsed BEFORE dropping the state —
      # panel visibility is server-rendered, so clearing the assigns alone
      # would orphan open panels the server no longer knows about.
      socket =
        Enum.reduce(socket.assigns.expanded_message_cache, socket, fn {id, message}, acc ->
          acc
          |> stream_insert(:ws_messages_stream, Map.put(message, :expanded, false))
          |> push_event("mark_row_expand_queued", %{id: id, queued: false})
        end)

      RowExpansion.notify(@expanded_param, MapSet.new())

      socket
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:expanded_message_cache, %{})
    else
      socket
    end
  end

  # Fetch full details for a message when expanding. A row not in the DB yet
  # is pending — the loader has logged why — and keeps its spinner queued
  # until the next load enriches it.
  defp fetch_or_mark_expanded(socket, message_id) do
    current_user = socket.assigns[:current_user]
    tenant_id = socket.assigns[:tenant_id]

    case WebSocketMessageLoader.load_expanded(message_id, current_user, tenant_id) do
      {:ok, message} ->
        socket
        |> update(:expanded_message_cache, &Map.put(&1, message_id, message))
        |> stream_insert(:ws_messages_stream, message)
        # Clear client-added queued-spinner class once data is loaded.
        |> push_event("mark_row_expand_queued", %{id: message_id, queued: false})

      {:error, _reason} ->
        push_event(socket, "mark_row_expand_queued", %{id: message_id, queued: false})
    end
  end

  # Draws an expanded row again when a value could not be masked again in
  # place: the masked row of the collapse cache, or the one the database
  # holds. What is peeked at is drawn from the `:peeked` assign.
  defp redraw_expanded_row(socket, message_id) do
    case Map.fetch(socket.assigns.expanded_message_cache, message_id) do
      {:ok, message} -> stream_insert(socket, :ws_messages_stream, message)
      :error -> fetch_or_mark_expanded(socket, message_id)
    end
  end

  # What Raw and Expand nested read a payload under: as stored while the
  # viewer is peeking at it, masked otherwise.
  defp payload_scope(socket, message_id),
    do: MaskingReveal.body_scope(socket.assigns, "wsm", message_id, "payload")

  # Panel visibility is server-rendered inline style, so a collapse MUST
  # re-render the row: a cache miss cannot be treated as a no-op.
  defp force_restream_message(socket, message_id) do
    case Map.pop(socket.assigns.expanded_message_cache, message_id) do
      {nil, _cache} ->
        restream_collapsed_from_db(socket, message_id)

      {message, updated_cache} ->
        socket
        |> assign(:expanded_message_cache, updated_cache)
        |> stream_insert(:ws_messages_stream, Map.put(message, :expanded, false))
        |> push_event("mark_row_expand_queued", %{id: message_id, queued: false})
    end
  end

  # Cache-miss collapse: re-fetch the base row so the panel actually closes.
  # A row missing from the DB is genuinely pending — there the panel was
  # never open and only the queued-spinner class needs clearing. The loader
  # logs every failure, so a failed read here only clears the spinner too.
  defp restream_collapsed_from_db(socket, message_id) do
    current_user = socket.assigns[:current_user]
    tenant_id = socket.assigns[:tenant_id]

    case WebSocketMessageLoader.load_base(message_id, current_user, tenant_id) do
      {:ok, message} ->
        Logger.debug(
          "[WS Messages] Collapse of #{message_id} missed the cache — re-streamed from DB"
        )

        socket
        |> stream_insert(:ws_messages_stream, Map.put(message, :expanded, false))
        |> push_event("mark_row_expand_queued", %{id: message_id, queued: false})

      {:error, _reason} ->
        push_event(socket, "mark_row_expand_queued", %{id: message_id, queued: false})
    end
  end

  # Enrich expanded messages during page load, clean stale expanded IDs and
  # rebuild the collapse cache from the rows actually enriched.
  defp enrich_expanded_messages(messages, expanded_rows, current_user, socket) do
    if MapSet.size(expanded_rows) == 0 do
      {messages, expanded_rows, %{}}
    else
      tenant_id = socket.assigns[:tenant_id]
      # RowExpansion.prune also upgrades the short ids the URL carries back to
      # the full ids the rows are keyed by.
      cleaned_expanded_rows = RowExpansion.prune(expanded_rows, Enum.map(messages, & &1.id))

      {enriched_messages, cache} =
        Enum.map_reduce(messages, %{}, fn message, cache ->
          message_id_str = to_string(message.id)

          if MapSet.member?(cleaned_expanded_rows, message_id_str) do
            case WebSocketMessageLoader.load_expanded(message_id_str, current_user, tenant_id) do
              {:ok, enriched} -> {enriched, Map.put(cache, message_id_str, enriched)}
              # Failed loads (logged by the loader) fall back to the base row
              # and stay out of the cache — the collapse path re-fetches from
              # the DB instead.
              {:error, _reason} -> {message, cache}
            end
          else
            {message, cache}
          end
        end)

      {enriched_messages, cleaned_expanded_rows, cache}
    end
  end
end
