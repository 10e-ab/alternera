defmodule ReactiveProxyWeb.Search.SimpleSearchTab do
  @moduledoc """
  Simple search filter panel for Search.
  Handles filter form display, updates, and search triggering.
  """
  use ReactiveProxyWeb, :live_component

  import ReactiveProxyWeb.Filters.ReactiveFilterCheckboxGroup

  alias ReactiveProxyWeb.ProxyMonitor.FilterHelpers

  import ReactiveProxyWeb.Components.SearchTiming
  import ReactiveProxyWeb.Components.SearchStatus

  @impl true
  def mount(socket) do
    {:ok, assign(socket, :initialized, false)}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:filters, assigns.filters)
      |> assign(:filter_form, assigns.filter_form)
      |> assign(:active_filter_count, assigns.active_filter_count)
      |> assign(:search_filters_collapsed, assigns.search_filters_collapsed)
      |> assign(:timezone, assigns.timezone)
      |> assign(:displayed_count, assigns.displayed_count)
      |> assign(:total_count, assigns.total_count)
      |> assign(:timeline_loading, assigns.timeline_loading)
      |> assign(:search_loading, assigns[:search_loading] || false)
      |> assign(:chunked_search_active, assigns[:chunked_search_active] || false)
      |> assign(:rows_scanned, assigns[:rows_scanned] || 0)
      |> assign(:accumulated_count, assigns[:accumulated_count] || 0)
      |> assign(:scan_complete, assigns[:scan_complete] || false)
      |> assign(:search_elapsed_ms, assigns[:search_elapsed_ms])
      |> assign(:timeline_elapsed_ms, assigns[:timeline_elapsed_ms])
      |> assign(:timeline_pending, assigns[:timeline_pending] || false)
      |> assign(:filter_errors, assigns[:filter_errors] || %{})
      |> assign(:initialized, true)

    {:ok, socket}
  end

  @impl true
  def handle_event("search", _params, socket) do
    send(self(), :simple_search)
    {:noreply, socket}
  end

  @impl true
  def handle_event("update_filters", %{"filters" => filters}, socket) do
    # Merge into existing filters so partial forms (e.g. collapsed date form) don't lose other
    # filter values like time_range.
    merged = Map.merge(socket.assigns.filters, filters)

    # Normalize methods: if it's an empty string from hidden input, convert to empty list
    normalized_filters =
      case merged["methods"] do
        "" -> Map.put(merged, "methods", [])
        methods when is_binary(methods) -> Map.put(merged, "methods", [])
        _ -> merged
      end

    send(self(), {:update_simple_filters, normalized_filters})

    {:noreply,
     socket
     |> assign(:filters, normalized_filters)
     |> assign(:filter_form, to_form(normalized_filters))}
  end

  @impl true
  def handle_event("clear_filters", _params, socket) do
    send(self(), :clear_simple_filters)
    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_simple_search", _params, socket) do
    send(self(), :toggle_simple_search)
    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_search_mode", _params, socket) do
    send(self(), :toggle_search_mode)
    {:noreply, socket}
  end

  @impl true
  def handle_event("time_range_changed", %{"filters" => filters}, socket) do
    # Merge new time range into existing filters (don't lose other filter values)
    updated_filters = Map.merge(socket.assigns.filters, filters)

    updated_filters =
      if updated_filters["time_range"] != "custom" do
        updated_filters
        |> Map.put("date_from", "")
        |> Map.put("date_to", "")
      else
        now = DateTime.utc_now()
        timezone = socket.assigns.timezone

        date_from =
          if updated_filters["date_from"] in ["", nil],
            do: FilterHelpers.format_datetime_local(DateTime.add(now, -10, :hour), timezone),
            else: updated_filters["date_from"]

        date_to =
          if updated_filters["date_to"] in ["", nil],
            do: FilterHelpers.format_datetime_local(now, timezone),
            else: updated_filters["date_to"]

        updated_filters
        |> Map.put("date_from", date_from)
        |> Map.put("date_to", date_to)
      end

    send(self(), {:update_simple_filters, updated_filters})

    {:noreply,
     socket
     |> assign(:filters, updated_filters)
     |> assign(:filter_form, to_form(updated_filters))}
  end
end
