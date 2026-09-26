defmodule ReactiveProxyWeb.ProxyMonitor.WebSocketMessagesTab do
  @moduledoc """
  LiveComponent for the WebSocket Messages tab in the Proxy Monitor.

  Displays WebSocket message data with filtering, pagination, and detailed view.

  This component owns its data, filters, sorting, and pagination - the parent only
  handles routing real-time updates and URL synchronization.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query
  import Ash.Expr

  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Proxy.WebSocketMessage
  alias ReactiveProxy.Search.MaskedSearch
  alias ReactiveProxy.Search.QueryBuilder
  alias ReactiveProxyWeb.Live.Shared.FrozenWindow
  alias ReactiveProxyWeb.ProxyMonitor.PaginationHelpers
  alias ReactiveProxyWeb.ProxyMonitor.Shared.RowExpansion
  alias ReactiveProxyWeb.ProxyMonitor.Shared.ScanCap
  alias ReactiveProxyWeb.ProxyMonitor.Shared.TabVisit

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
     |> assign(:ws_message_filters, default_filters())
     |> assign(:ws_message_filter_form, to_form(default_filters()))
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
     |> assign(:scan_cap_limit, nil)
     |> assign(:filter_errors, %{})
     |> stream(:ws_messages_stream, [])}
  end

  @impl true
  def update(%{websocket_message: message}, socket) do
    # Handle real-time WebSocket message updates from parent
    socket = handle_message_update(socket, message, id_window(socket))
    {:ok, socket}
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
    expanded_rows = MapSet.put(socket.assigns.expanded_rows, row_id)
    RowExpansion.notify(@expanded_param, expanded_rows)

    socket =
      socket
      |> assign(:expanded_rows, expanded_rows)
      |> fetch_or_mark_expanded(row_id)

    {:ok, socket}
  end

  def update(%{collapse_row: row_id}, socket) do
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, row_id)
    RowExpansion.notify(@expanded_param, expanded_rows)

    socket =
      socket
      |> assign(:expanded_rows, expanded_rows)
      |> force_restream_message(row_id)

    {:ok, socket}
  end

  def update(%{set_time_range: :custom}, socket) do
    timezone = socket.assigns[:timezone] || "UTC"
    current_filters = socket.assigns.ws_message_filters
    existing_from = current_filters["date_from"]
    existing_to = current_filters["date_to"]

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
      |> assign(:ws_message_filter_form, to_form(filters))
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

  def update(%{set_time_range: time_range}, socket) do
    filters =
      socket.assigns.ws_message_filters
      |> Map.put("time_range", to_string(time_range))
      |> Map.put("date_from", "")
      |> Map.put("date_to", "")

    {:ok,
     socket
     |> assign(:ws_message_filters, filters)
     |> assign(:ws_message_filter_form, to_form(filters))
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
    socket =
      socket
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:current_user, assigns[:current_user])
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:filters_collapsed, assigns[:filters_collapsed] || false)
      # Parent tracks paused and pending_updates globally
      |> assign(:paused, assigns[:initial_paused] || false)
      |> assign(:paused_at, assigns[:paused_at])
      |> assign(:pending_updates, assigns[:pending_updates] || 0)
      # Auto-pause settings from parent
      |> assign(:auto_pause_enabled, assigns[:auto_pause_enabled] || false)
      |> assign(:auto_paused, assigns[:auto_paused] || false)
      |> maybe_initialize(assigns)

    {:ok, socket}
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
          FilterHelpers.default_custom_date_range(initial_date_from, initial_date_to, timezone)
        else
          {initial_date_from, initial_date_to}
        end

      # Merge shared time_range into filters if not already set
      filters_with_time_range =
        Map.merge(initial_filters, %{
          "time_range" => to_string(initial_time_range),
          "date_from" => initial_date_from,
          "date_to" => initial_date_to
        })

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
      |> assign(:ws_message_filter_form, to_form(filters_with_time_range))
      |> assign(:ws_active_filter_count, count_active_filters(filters_with_time_range))
      |> assign(:date_from, initial_date_from)
      |> assign(:date_to, initial_date_to)
      |> assign(:filter_errors, initial_filter_errors)
      |> assign(:ws_messages_page, SafeParams.to_page(assigns[:initial_page]))
      |> then(fn socket ->
        if map_size(initial_filter_errors) == 0 do
          load_websocket_messages(socket)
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
    incoming = Map.get(params, "ws_message_filters", %{})
    filters = Map.merge(socket.assigns.ws_message_filters, incoming)

    # Cancel previous timer if it exists
    if socket.assigns[:ws_message_filter_timer] do
      Process.cancel_timer(socket.assigns.ws_message_filter_timer)
    end

    # Check if clearing a field (should apply immediately)
    is_clearing = clearing_filter?(socket.assigns.ws_message_filters, filters)

    # Check if time_range changed (should apply immediately)
    time_range_changed = filters["time_range"] != socket.assigns.ws_message_filters["time_range"]

    # Switching to "custom" — fill defaults and show date inputs
    if time_range_changed and filters["time_range"] == "custom" do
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

      socket =
        socket
        |> assign(:ws_message_filter_ref, nil)
        |> assign(:ws_message_filters, filters)
        |> assign(:ws_message_filter_form, to_form(filters))
        |> assign(:date_from, date_from)
        |> assign(:date_to, date_to)
        |> assign(:filter_errors, %{})
        |> assign(:ws_message_filter_timer, nil)

      notify_parent({:url_params_changed, filters_to_url_params(filters)})
      {:noreply, socket}
    else
      # For text inputs, use debounce (unless clearing or time_range changed)
      should_debounce =
        has_text_input_changes?(socket.assigns.ws_message_filters, filters) and
          not is_clearing and not time_range_changed

      if should_debounce do
        # Debounce text inputs by 300ms for data loading, but run validation immediately
        # so errors appear as the user types without waiting for the debounce to fire.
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

        socket =
          socket
          |> assign(:ws_message_filters, filters)
          |> assign(:ws_message_filter_form, to_form(filters))
          |> assign(:filter_errors, filter_errors)
          |> assign(:ws_message_filter_timer, timer)
          |> assign(:ws_message_filter_ref, ref)
          |> assign(:loading, true)

        {:noreply, socket}
      else
        # Apply filters immediately for dropdowns, clearing, or time_range changes
        # Invalidate any pending debounce so a stale timer can't overwrite
        socket =
          socket
          |> assign(:ws_message_filter_ref, nil)
          |> apply_filters_immediately(filters)

        {:noreply, socket}
      end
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
        force_restream_message(socket, row_id)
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

  # Fetches the raw payload instead of the page carrying a second copy of every
  # message body (see the same handler in HttpTab for the measurements).
  def handle_event("show_raw_body", params, socket) do
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]

    payload =
      case fetch_message_payload(record_id, socket.assigns.tenant_id) do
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

    # Fetch the full message to get the complete payload
    case fetch_message_payload(record_id, tenant_id) do
      {:ok, payload} ->
        socket =
          push_event(socket, "update_body_display", %{
            "body_id" => body_id,
            "is_expanded" => true,
            "expanded_content" => payload
          })

        {:noreply, socket}

      {:error, _reason} ->
        {:noreply, socket}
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
    |> assign(:ws_message_filter_form, to_form(cleared_filters))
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
    # One window for the whole batch: `id_window/1` reads the clock, and every
    # message in a batch is judged against the same reload query anyway.
    window = id_window(socket)

    # Process each message in the batch
    Enum.reduce(batch.messages, socket, fn message, acc_socket ->
      case message do
        {:websocket_message_created, ws_message} ->
          handle_message_update(acc_socket, ws_message, window)

        _ ->
          acc_socket
      end
    end)
  end

  defp handle_message_update(socket, message, window) do
    if socket.assigns.paused do
      assign(socket, :pending_updates, socket.assigns.pending_updates + 1)
    else
      # Only stream updates when on page 1 - otherwise just count new messages
      if socket.assigns.ws_messages_page == 1 do
        # Check if message passes current filters
        if live_message_passes_filters?(socket, message, window) do
          message = prepare_row(message, socket.assigns.tenant_id)

          per_page = socket.assigns[:ws_messages_per_page] || @page_size

          socket
          |> maybe_trim_expanded_state()
          |> stream_insert(:ws_messages_stream, message, at: 0, limit: per_page)
        else
          socket
        end
      else
        # Not on page 1 - just increment the new messages counter
        update(socket, :new_ws_messages_count, &(&1 + 1))
      end
    end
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
        MaskedSearch.mask_for_matching(message, MaskedSearch.config(socket.assigns.tenant_id))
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

    case filters["time_range"] do
      "custom" ->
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

      minutes when is_binary(minutes) and minutes != "" ->
        case Integer.parse(minutes) do
          {n, ""} ->
            cutoff = paused_at |> FrozenWindow.now() |> DateTime.add(-n * 60, :second)
            {UUIDv7.from_datetime(cutoff), nil}

          _ ->
            nil
        end

      _ ->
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

  defp apply_filters_immediately(socket, filters) do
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
      |> assign(:ws_message_filter_form, to_form(filters))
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

    notify_parent({:url_params_changed, filters_to_url_params(filters)})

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

  # Data loading functions

  defp load_websocket_messages(socket) do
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
    {cutoff, time_range_desc} = calculate_time_cutoff(filters, socket, timezone)

    # When column filters are active, cap the scan window to prevent slow scans
    {cutoff, scan_capped_from, scan_cap_limit} =
      ScanCap.maybe_tighten_date_range(
        cutoff,
        nil,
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
      |> apply_message_filters(filters, timezone, socket.assigns[:paused_at], tenant_id)

    # Build paginated query with per_page + 1 (sentinel pattern - no COUNT query needed)
    query =
      list_query
      |> Ash.Query.sort(id: :desc)
      |> Ash.Query.limit(per_page + 1)
      |> Ash.Query.offset(offset)
      |> Ash.Query.select(ws_message_base_fields())
      |> Ash.Query.load(session: ws_session_fields_for_rows())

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
      |> assign(:scan_cap_limit, scan_cap_limit)
      |> stream(:ws_messages_stream, [], reset: true)
      |> sync_expanded_rows([])
    else
      # Cache session URLs on each message for resilient display, and mask
      # the payload for this tenant.
      messages = Enum.map(messages, &prepare_row(&1, tenant_id))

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

  # `now` is the pause anchor while frozen, so the lower bound stops sliding;
  # the upper bound is closed by FrozenWindow.apply_ceiling/2 on the query.
  defp calculate_time_cutoff(filters, socket, timezone) do
    now = FrozenWindow.now(socket.assigns[:paused_at])

    case filters["time_range"] do
      "custom" ->
        date_from = filters["date_from"] || socket.assigns[:date_from]
        date_to = filters["date_to"] || socket.assigns[:date_to]

        {from_date, _to_date} = calculate_date_range(:custom, date_from, date_to, timezone)
        {from_date || DateTime.add(now, -5 * 60, :second), "custom"}

      time_range when is_binary(time_range) and time_range != "" ->
        minutes = String.to_integer(time_range)
        {DateTime.add(now, -minutes * 60, :second), "#{minutes} minutes"}

      _ ->
        minutes = 1440
        {DateTime.add(now, -minutes * 60, :second), "#{minutes} minutes (default)"}
    end
  rescue
    _ ->
      now = FrozenWindow.now(socket.assigns[:paused_at])
      {DateTime.add(now, -1440 * 60, :second), "1440 minutes (default)"}
  end

  defp apply_message_filters(query, filters, timezone, paused_at, tenant_id) do
    query
    |> filter_by_session_id(filters["session_id"])
    |> filter_by_url(filters["url"])
    |> filter_by_direction(filters["direction"])
    |> filter_by_message_type(filters["message_type"])
    |> filter_by_time_range(filters["time_range"], paused_at)
    |> filter_by_custom_date_range(filters["date_from"], filters["date_to"], timezone)
    |> filter_by_payload(filters["payload"], MaskedSearch.config(tenant_id))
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

  defp filter_by_time_range(query, "custom", _paused_at), do: query

  defp filter_by_time_range(query, time_range_str, paused_at)
       when is_binary(time_range_str) and time_range_str != "" do
    minutes = String.to_integer(time_range_str)
    cutoff = FrozenWindow.now(paused_at) |> DateTime.add(-minutes * 60, :second)
    cutoff_id = UUIDv7.from_datetime(cutoff)
    Ash.Query.filter(query, id >= ^cutoff_id)
  rescue
    _ -> query
  end

  defp filter_by_time_range(query, _, _paused_at), do: query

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

  # Field selection helpers - base fields for table rows (minimal), expand fields loaded on-demand
  defp ws_message_base_fields do
    [
      :id,
      :session_id,
      :direction,
      :message_type,
      :payload_size,
      :payload_preview,
      :is_truncated,
      :timestamp,
      :sequence_number
    ]
  end

  defp ws_session_fields_for_rows do
    [:upstream_url]
  end

  defp ws_message_expand_fields do
    [
      :payload_text,
      :payload_binary,
      :payload_storage_type,
      :opcode,
      :is_masked,
      :is_compressed,
      :is_fragmented,
      :metadata
    ]
  end

  defp ws_session_expand_fields do
    [:upstream_url, :query_params, :headers]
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

  # Everything a row needs before it is streamed: the session URL cached on
  # the map, and the payload masked for display. Masking happens here and in
  # `fetch_message_payload/2`, never in storage — the recorder redacts, the
  # tab masks (docs/internals/chapters/recording.adoc, "Masking").
  defp prepare_row(message, tenant_id) do
    message
    |> cache_session_url()
    |> mask_payload_for_display(tenant_id)
    |> mask_session_for_display(tenant_id)
  end

  # The expanded row shows the session's upgrade headers and query params;
  # mask them the way the Sessions tab and the HTTP view do.
  defp mask_session_for_display(%{session: %{} = session} = message, tenant_id)
       when not is_struct(session, Ash.NotLoaded) do
    %{message | session: DataMasker.mask_session_for_display(session, tenant_id)}
  end

  defp mask_session_for_display(message, _tenant_id), do: message

  # Applies the tenant's mask_body_patterns to the text forms of the payload.
  # `payload_binary` is left alone, as `DataMasker.mask_record_body/1` leaves
  # HTTP binary bodies alone.
  defp mask_payload_for_display(message, tenant_id) do
    Enum.reduce([:payload_preview, :payload_text], message, fn key, acc ->
      case Map.get(acc, key) do
        text when is_binary(text) -> Map.put(acc, key, DataMasker.mask_body(text, tenant_id))
        _ -> acc
      end
    end)
  end

  # Cache session URL directly on the message map so it survives stream re-renders.
  # Falls back gracefully if session is not loaded.
  defp cache_session_url(message) do
    url =
      case message do
        %{session: %{upstream_url: url}} when is_binary(url) -> url
        %{_cached_session_url: url} when is_binary(url) -> url
        _ -> nil
      end

    if url, do: Map.put(message, :_cached_session_url, url), else: message
  end

  # Fetch full details for a message when expanding
  defp fetch_or_mark_expanded(socket, message_id) do
    current_user = socket.assigns[:current_user]
    tenant_id = socket.assigns[:tenant_id]

    case Ash.get(WebSocketMessage, message_id, actor: current_user, tenant: tenant_id) do
      {:ok, message} ->
        case Ash.load(
               message,
               ws_message_expand_fields() ++ [session: ws_session_expand_fields()],
               actor: current_user,
               tenant: tenant_id
             ) do
          {:ok, loaded_message} ->
            cached = prepare_row(loaded_message, tenant_id)

            socket
            |> update(:expanded_message_cache, &Map.put(&1, message_id, cached))
            |> stream_insert(:ws_messages_stream, Map.put(cached, :expanded, true))
            # Clear client-added queued-spinner class once data is loaded.
            |> push_event("mark_row_expand_queued", %{id: message_id, queued: false})

          {:error, error} ->
            Logger.warning("[WS Messages] Failed to load message details: #{inspect(error)}")
            push_event(socket, "mark_row_expand_queued", %{id: message_id, queued: false})
        end

      {:error, error} ->
        Logger.debug("[WS Messages] Message not found in DB: #{inspect(error)}")
        push_event(socket, "mark_row_expand_queued", %{id: message_id, queued: false})
    end
  end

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
  # never open and only the queued-spinner class needs clearing.
  defp restream_collapsed_from_db(socket, message_id) do
    current_user = socket.assigns[:current_user]
    tenant_id = socket.assigns[:tenant_id]

    result =
      with {:ok, _uuid} <- Ecto.UUID.cast(message_id) do
        WebSocketMessage
        |> Ash.Query.filter(id == ^message_id)
        |> Ash.Query.select(ws_message_base_fields())
        |> Ash.Query.load(session: ws_session_fields_for_rows())
        |> Ash.Query.limit(1)
        |> Ash.read_one(actor: current_user, tenant: tenant_id)
      end

    case result do
      {:ok, %WebSocketMessage{} = message} ->
        Logger.debug(
          "[WS Messages] Collapse of #{message_id} missed the cache — re-streamed from DB"
        )

        socket
        |> stream_insert(
          :ws_messages_stream,
          message |> prepare_row(tenant_id) |> Map.put(:expanded, false)
        )
        |> push_event("mark_row_expand_queued", %{id: message_id, queued: false})

      {:error, reason} ->
        Logger.error(
          "[WS Messages] Failed to re-fetch message #{message_id} for collapse: #{inspect(reason)}"
        )

        push_event(socket, "mark_row_expand_queued", %{id: message_id, queued: false})

      _pending_or_invalid ->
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
            case load_expanded_message(message, current_user, tenant_id) do
              {:ok, enriched} -> {enriched, Map.put(cache, message_id_str, enriched)}
              # Failed loads fall back to the base row and stay out of the
              # cache — the collapse path re-fetches from the DB instead.
              :error -> {message, cache}
            end
          else
            {message, cache}
          end
        end)

      {enriched_messages, cleaned_expanded_rows, cache}
    end
  end

  defp load_expanded_message(message, current_user, tenant_id) do
    with {:ok, db_message} <-
           Ash.get(WebSocketMessage, message.id, actor: current_user, tenant: tenant_id),
         {:ok, loaded_message} <-
           Ash.load(
             db_message,
             ws_message_expand_fields() ++ [session: ws_session_expand_fields()],
             actor: current_user,
             tenant: tenant_id
           ) do
      {:ok, loaded_message |> prepare_row(tenant_id) |> Map.put(:expanded, true)}
    else
      {:error, error} ->
        Logger.warning(
          "[WS Messages] Failed to load expanded message #{message.id}: #{inspect(error)}"
        )

        :error
    end
  end

  defp fetch_message_payload(message_id, tenant_id) do
    case WebSocketMessage
         |> Ash.Query.filter(id == ^message_id)
         |> Ash.Query.select([:payload_text, :payload_binary, :payload_preview])
         |> Ash.read_one(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id) do
      {:ok, nil} ->
        {:error, :not_found}

      {:ok, message} ->
        payload =
          cond do
            message.payload_text -> DataMasker.mask_body(message.payload_text, tenant_id)
            message.payload_binary -> Base.encode64(message.payload_binary)
            true -> DataMasker.mask_body(message.payload_preview || "", tenant_id)
          end

        {:ok, payload}

      {:error, reason} ->
        Logger.error("Failed to fetch WebSocket message payload: #{inspect(reason)}")
        {:error, reason}
    end
  end
end
