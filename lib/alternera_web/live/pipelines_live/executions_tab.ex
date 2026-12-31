defmodule AlterneraWeb.PipelinesLive.ExecutionsTab do
  @moduledoc """
  LiveComponent for the Executions tab on the Pipelines page.

  Displays pipeline execution history with filtering, pagination, and details view.
  This component owns its data, filters, and pagination - the parent only
  handles routing real-time StreamBuffer batches and URL synchronization.
  """

  use AlterneraWeb, :live_component
  require Logger
  require Ash.Query

  alias Alternera.Pipelines.AsyncRun
  alias Alternera.Pipelines.Triggers
  import Ash.Expr

  alias Alternera.Pipelines.DeletedNames
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.RecordedClient
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Search.QueryBuilder
  alias Alternera.SettingsCache
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.Components.ExchangeChanges
  alias AlterneraWeb.Live.Shared.ExpansionIds
  alias AlterneraWeb.Live.Shared.FrozenWindow
  alias AlterneraWeb.Periods
  alias AlterneraWeb.ProxyMonitor.PaginationHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.ScanCap
  alias Ash.Query.Aggregate

  import AlterneraWeb.Components.PipelineExecutionComponents,
    only: [pipeline_executions_table: 1]

  @page_size 20

  # The quick filters' counts are read again this long after a live
  # execution, at most once in that time.
  @recount_ms 5_000

  # URL param carrying this tab's expanded rows, so an expanded execution
  # survives tab switches, navigation away and back, and reloads. Published to
  # the parent on the same `url_params_changed` channel as the filters; the
  # parent merges the single key and drops it when the value is empty.
  @expanded_param "pipelines_exec_expanded"

  # URL param carrying the page, so a reload or a shared link lands on it.
  # Published with the expanded rows after every load, which is also where a
  # page past the end has been clamped; page 1 publishes "" (param dropped).
  @page_param "pipelines_exec_page"

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:pipelines_page, 1)
     |> assign(:executions_per_page, @page_size)
     |> assign(:has_next_page, false)
     |> assign(:new_executions_count, 0)
     |> assign(:paused, false)
     |> assign(:paused_at, nil)
     |> assign(:pending_updates, 0)
     |> assign(:pipelines_time_range, 60)
     |> assign(:time_anchor, nil)
     |> assign(:pipelines_custom_range, false)
     |> assign(:pipelines_filters, default_filters())
     |> assign(:pipelines_active_filter_count, 0)
     |> assign(:loading, false)
     |> assign(:filter_errors, %{})
     |> assign(:filters_collapsed, true)
     |> assign(:expanded_rows, MapSet.new())
     |> assign(:loaded_rows, [])
     # Per expanded execution id, what the pipelines changed on its exchange
     # (`ExchangeChanges.t()`): read when the row expands, dropped when it
     # collapses or leaves the page. Collapsed rows read nothing.
     |> assign(:changes, %{})
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     |> assign(:scan_capped_from, nil)
     |> assign(:scan_capped_to, nil)
     |> assign(:scan_cap_limit, nil)
     |> assign(:recount_scheduled, false)
     # The tenant's environments, for the Environment filter and the rows'
     # Environment line, read once per tenant (`assign_environments/1`).
     |> assign(:environments, [])
     |> assign(:environment_names, [])
     |> stream(:pipeline_executions, [])}
  end

  @impl true
  def update(%{execution_batch: batch}, socket) do
    # Handle batched pipeline executions forwarded from the parent LiveView
    socket = process_pipeline_batch(socket, batch)
    {:ok, socket}
  end

  def update(%{expand_row: row_id}, socket) do
    expanded_rows = MapSet.put(socket.assigns.expanded_rows, row_id)
    notify_row_expansion(expanded_rows)
    {:ok, assign(socket, :expanded_rows, expanded_rows)}
  end

  def update(%{collapse_row: row_id}, socket) do
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, row_id)
    notify_row_expansion(expanded_rows)
    {:ok, assign(socket, :expanded_rows, expanded_rows)}
  end

  # A quick filter in the page's sidebar, which is the Status filter.
  def update(%{show_only: kind}, socket) do
    status = if kind == "error", do: "error", else: "all"
    {:ok, put_filters(socket, Map.put(socket.assigns.pipelines_filters, "status", status))}
  end

  def update(%{recount: true}, socket),
    do: {:ok, socket |> assign(:recount_scheduled, false) |> load_counts()}

  def update(%{clear_filters: true}, socket) do
    {:ok, do_clear_pipelines_filters(socket)}
  end

  # Pause state pushed down from the parent when the shared `paused` URL param
  # changes (e.g. back/forward navigation). Idempotent — toggle_pause already
  # applied the flip locally for the common button-click case.
  def update(%{set_paused: paused} = assigns, socket) do
    previous_anchor = socket.assigns[:paused_at]
    new_anchor = assigns[:paused_at]
    was_paused = socket.assigns.paused

    socket =
      socket
      |> assign(:paused_at, new_anchor)
      |> assign(:paused, paused)

    cond do
      # Resumed: the ceiling is gone, so re-read to reveal what arrived frozen
      was_paused and not paused ->
        {:ok, socket |> assign(:pending_updates, 0) |> load_pipeline_executions()}

      # Moved to a different frozen window (a shared link, or history): the
      # rows on screen belong to the anchor we just left
      paused and was_paused and new_anchor != previous_anchor ->
        {:ok, load_pipeline_executions(socket)}

      true ->
        {:ok, socket}
    end
  end

  def update(%{set_time_range: :custom}, socket) do
    {:ok,
     socket
     |> assign(:pipelines_time_range, :custom)
     |> assign(:time_anchor, nil)
     |> assign(:pipelines_custom_range, true)}
  end

  def update(%{set_time_range: time_range}, socket) do
    {:ok,
     socket
     |> assign(:pipelines_time_range, time_range)
     |> assign(:time_anchor, nil)
     |> assign(:pipelines_custom_range, false)
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     |> assign(:pipelines_page, 1)
     |> load_pipeline_executions()}
  end

  def update(%{refresh: true}, socket) do
    # Refresh data when tab becomes visible again (after being paused/hidden)
    # Only refresh if on page 1 - if user is browsing history (page > 1), don't disrupt them
    # Also don't refresh if user has expanded rows (they're looking at details)
    has_expanded = MapSet.size(socket.assigns.expanded_rows) > 0

    if socket.assigns.pipelines_page == 1 and not has_expanded do
      {:ok, load_pipeline_executions(socket)}
    else
      {:ok, socket}
    end
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:current_user, assigns.current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:return_to, assigns[:return_to])
      |> assign_environments()
      |> maybe_initialize(assigns)

    {:ok, socket}
  end

  defp maybe_initialize(socket, assigns) do
    if socket.assigns.initialized do
      socket
    else
      # Load initial values from parent (URL params)
      initial_filters = assigns[:initial_pipelines_filters] || default_filters()
      initial_time_range = assigns[:initial_time_range] || 60
      initial_date_from = assigns[:initial_date_from] || ""
      initial_date_to = assigns[:initial_date_to] || ""

      initial_filter_errors =
        if initial_time_range == :custom do
          FilterHelpers.validate_date_range_fields(%{}, initial_date_from, initial_date_to)
        else
          %{}
        end

      socket
      |> assign(:initialized, true)
      |> assign(:pipelines_filters, initial_filters)
      |> assign(:pipelines_active_filter_count, count_active_filters(initial_filters))
      |> assign(:filter_errors, initial_filter_errors)
      |> assign(:pipelines_time_range, initial_time_range)
      |> assign(:time_anchor, assigns[:initial_time_anchor])
      |> assign(:pipelines_custom_range, initial_time_range == :custom)
      |> assign(:date_from, initial_date_from)
      |> assign(:date_to, initial_date_to)
      |> assign(:paused, assigns[:initial_paused] || false)
      |> assign(:paused_at, assigns[:paused_at])
      |> assign(:expanded_rows, parse_comma_set(assigns[:initial_expanded_rows]))
      |> assign(:pipelines_page, assigns[:initial_page] || 1)
      |> load_pipeline_executions()
    end
  end

  defp parse_comma_set(value) when is_binary(value) and value != "" do
    value |> String.split(",", trim: true) |> MapSet.new()
  end

  defp parse_comma_set(_value), do: MapSet.new()

  # Event handlers - component owns all event handling

  @impl true
  # Server-driven row expansion. Stream rows do not re-render when an assign
  # changes, so the row has to be re-inserted on both expand and collapse for
  # the details panel to appear or disappear. Expanding reads what the
  # pipelines changed on the exchange; collapsing drops it.
  def handle_event("toggle_expand", %{"id" => row_id}, socket) do
    expanding? = not MapSet.member?(socket.assigns.expanded_rows, row_id)

    expanded_rows =
      if expanding?,
        do: MapSet.put(socket.assigns.expanded_rows, row_id),
        else: MapSet.delete(socket.assigns.expanded_rows, row_id)

    notify_row_expansion(expanded_rows)

    socket =
      case Enum.find(socket.assigns.loaded_rows, &(to_string(&1.id) == row_id)) do
        nil ->
          socket

        row ->
          socket
          |> then(fn socket ->
            if expanding?,
              do: put_changes(socket, row),
              else: update(socket, :changes, &Map.delete(&1, row_id))
          end)
          |> stream_insert(:pipeline_executions, row)
      end

    {:noreply, assign(socket, :expanded_rows, expanded_rows)}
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
        |> load_pipeline_executions()
      end

    # Notify parent to update StreamBuffer pause state
    send(self(), {:pipeline_executions_pause_changed, new_paused})

    {:noreply, socket}
  end

  def handle_event("toggle_filters", _params, socket) do
    {:noreply, assign(socket, :filters_collapsed, !socket.assigns.filters_collapsed)}
  end

  def handle_event("update_executions_filters", params, socket) do
    filters = Map.get(params, "pipelines_filters", %{})

    # Validate and normalize the filters
    normalized_filters = %{
      "pipeline_name" => Map.get(filters, "pipeline_name", ""),
      "host" => Map.get(filters, "host", ""),
      "exchange_id" => Map.get(filters, "exchange_id", ""),
      "status" => Map.get(filters, "status", "all"),
      "path" => Map.get(filters, "path", ""),
      "source" => source_filter(filters["source"], socket.assigns.pipelines_filters["source"]),
      "environment" => EnvironmentTag.sanitize_filter(Map.get(filters, "environment", ""))
    }

    {:noreply, put_filters(socket, normalized_filters)}
  end

  def handle_event("clear_executions_filters", _params, socket) do
    {:noreply, do_clear_pipelines_filters(socket)}
  end

  # The option naming an earlier window ‹ › stepped to: the range is kept.
  def handle_event("change_executions_time_range", %{"time_range" => ""}, socket),
    do: {:noreply, socket}

  def handle_event("change_executions_time_range", %{"time_range" => "custom"}, socket) do
    socket =
      socket
      |> assign(:pipelines_time_range, :custom)
      |> assign(:time_anchor, nil)
      |> assign(:pipelines_custom_range, true)

    notify_parent({:url_params_changed, %{"time_range" => "custom", "time_at" => ""}})

    {:noreply, socket}
  end

  def handle_event("change_executions_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = DatetimeHelpers.parse_time_range(time_range_str, 60)

    notify_parent(
      {:url_params_changed, %{"time_range" => time_range_str, "time_at" => "", @page_param => ""}}
    )

    socket =
      socket
      |> assign(:pipelines_time_range, time_range)
      |> assign(:time_anchor, nil)
      |> assign(:pipelines_custom_range, false)
      |> assign(:pipelines_page, 1)
      |> load_pipeline_executions()

    {:noreply, socket}
  end

  # The time range's ‹ ›: the window before or after — see `Periods`. A
  # period or rolling range keeps its range and moves its anchor; a custom one
  # moves its dates.
  def handle_event("step_range", %{"dir" => dir}, socket) do
    %{pipelines_time_range: range, time_anchor: anchor, date_from: from, date_to: to} =
      socket.assigns

    case Periods.step_target(range, anchor, from, to, socket.assigns.timezone, dir) do
      {:anchor, anchor} ->
        notify_parent(
          {:url_params_changed, %{"time_at" => Periods.to_param(anchor) || "", @page_param => ""}}
        )

        {:noreply,
         socket
         |> assign(:time_anchor, anchor)
         |> assign(:pipelines_page, 1)
         |> load_pipeline_executions()}

      {:dates, date_from, date_to} ->
        handle_date_range_change(socket, date_from, date_to)

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("change_executions_date_range", %{"pipelines_date_from" => date_from}, socket) do
    handle_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_executions_date_range", %{"pipelines_date_to" => date_to}, socket) do
    handle_date_range_change(socket, socket.assigns.date_from, date_to)
  end

  def handle_event("pipelines_page_change", %{"page" => page_str}, socket) do
    page = String.to_integer(page_str)

    socket =
      socket
      |> assign(:pipelines_page, page)
      |> load_pipeline_executions()
      # Reset counter when navigating to page 1
      |> then(fn socket ->
        if page == 1 do
          assign(socket, :new_executions_count, 0)
        else
          socket
        end
      end)

    {:noreply, socket}
  end

  def handle_event("refresh", _params, socket) do
    socket =
      socket
      |> assign(:pipelines_page, 1)
      |> load_pipeline_executions()

    {:noreply, socket}
  end

  # The quick filters' counts (`load_counts/1`), for the page's sidebar.
  @impl true
  def handle_async(:counts, {:ok, counts}, socket) do
    send(self(), {:tab_views, "executions", counts})
    {:noreply, socket}
  end

  def handle_async(:counts, {:exit, reason}, socket) do
    Logger.error(
      "Counting the pipeline executions of tenant #{socket.assigns.tenant_id} stopped: " <>
        inspect(reason)
    )

    send(self(), {:tab_views, "executions", %{}})
    {:noreply, socket}
  end

  # Private functions

  defp put_filters(socket, filters) do
    # Notify the parent for URL sync before loading: the load republishes the
    # page, and sending the filters first puts them and the dropped page into
    # one patch instead of two.
    notify_parent(
      {:url_params_changed, filters |> filters_to_url_params() |> Map.put(@page_param, "")}
    )

    socket
    |> assign(:pipelines_filters, filters)
    |> assign(:pipelines_active_filter_count, count_active_filters(filters))
    |> assign(:pipelines_page, 1)
    |> load_pipeline_executions()
  end

  # The "Started by" select's value: one of its four options, else the one
  # the list already shows (a collapsed panel posts no select, a stale client
  # may post anything).
  defp source_filter(source, _current) when source in ["traffic", "triggered", "async", "all"],
    do: source

  defp source_filter(_source, current), do: current || "all"

  # Clear resets every filter, "Started by" included (back to All).
  defp do_clear_pipelines_filters(socket) do
    initial_filters = default_filters()

    notify_parent(
      {:url_params_changed,
       %{
         "pipelines_pipeline_name" => "",
         "pipelines_host" => "",
         "pipelines_exchange_id" => "",
         "pipelines_status" => "",
         "pipelines_path" => "",
         "pipelines_source" => "",
         "pipelines_environment" => "",
         @page_param => ""
       }}
    )

    socket
    |> assign(:pipelines_filters, initial_filters)
    |> assign(:pipelines_active_filter_count, 0)
    |> assign(:filter_errors, %{})
    |> assign(:pipelines_page, 1)
    |> load_pipeline_executions()
  end

  defp default_filters do
    %{
      "pipeline_name" => "",
      "host" => "",
      "exchange_id" => "",
      "status" => "all",
      "path" => "",
      "source" => "all",
      "environment" => ""
    }
  end

  # "source" (the "Started by" select) counts as a filter when it is not the
  # default, All, so Clear is offered and resets it.
  defp count_active_filters(filters) do
    filters
    |> Enum.count(fn
      {"status", "all"} -> false
      {"source", source} -> source in ["traffic", "triggered", "async"]
      {_key, value} -> value != nil and value != ""
    end)
  end

  defp filters_to_url_params(filters) do
    # Use "pipelines_" prefix to avoid conflicts with the pipelines-list filter params.
    # The default status is left out ("" drops the param), so an untouched
    # Status select does not write `pipelines_status=all` into every filter change.
    %{
      "pipelines_pipeline_name" => filters["pipeline_name"],
      "pipelines_host" => filters["host"],
      "pipelines_exchange_id" => filters["exchange_id"],
      "pipelines_status" => if(filters["status"] == "all", do: "", else: filters["status"]),
      "pipelines_path" => filters["path"],
      "pipelines_source" =>
        if(filters["source"] in ["traffic", "triggered", "async"],
          do: filters["source"],
          else: ""
        ),
      "pipelines_environment" => filters["environment"] || ""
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
        |> assign(:pipelines_page, 1)
        |> load_pipeline_executions()
      else
        socket
      end

    url_params =
      socket.assigns.pipelines_filters
      |> filters_to_url_params()
      |> Map.merge(%{"pipelines_date_from" => date_from, "pipelines_date_to" => date_to})

    notify_parent({:url_params_changed, url_params})

    {:noreply, socket}
  end

  # A batch holds up to a hundred executions of the last 200 ms, oldest first,
  # and the stream keeps `@page_size` rows, so at most the newest `@page_size`
  # of the tenant's executions are inserted; the rest would be pushed out of
  # the stream by the same batch. Paused, or on a later page, the batch only
  # counts: nothing is read for rows that are not shown. The rows that are
  # shown get their pipeline (`pipeline_display_fields/0`) in one query.
  defp process_pipeline_batch(socket, batch) do
    tenant_id = normalize_tenant_id(socket.assigns.tenant_id)

    executions =
      if is_nil(tenant_id) do
        []
      else
        for {:pipeline_execution, execution} <- batch.messages,
            normalize_tenant_id(execution.tenant_id) == tenant_id,
            do: execution
      end

    cond do
      executions == [] ->
        socket

      socket.assigns.paused ->
        update(socket, :pending_updates, &(&1 + length(executions)))

      socket.assigns.pipelines_page != 1 ->
        socket
        |> update(:new_executions_count, &(&1 + length(executions)))
        |> schedule_recount()

      true ->
        bounds = DatetimeHelpers.id_bounds(effective_date_range(socket))

        executions
        |> Enum.take(-@page_size)
        |> with_pipelines(socket)
        |> Enum.reduce(socket, &insert_live_execution(&2, &1, bounds))
        |> schedule_recount()
    end
  end

  # The broadcast record is a plain map with a `pipeline_id`; the row reads
  # `execution.pipeline` the way it does for a loaded page, and `nil` (a
  # pipeline deleted since) gets the name its versions last recorded.
  # Reading the pipelines by id, not the executions back from the database,
  # also shows an execution whose row the recorder has not written yet.
  defp with_pipelines(executions, socket) do
    ids = executions |> Enum.map(& &1.pipeline_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    pipelines = read_pipelines_by_id(ids, socket)

    executions
    |> Enum.map(&Map.put(&1, :pipeline, Map.get(pipelines, &1.pipeline_id)))
    |> DeletedNames.put_on_executions(socket.assigns.tenant_id)
    |> RecordedClient.put_plan_names(socket.assigns.tenant_id)
    |> put_environments(socket)
  end

  defp read_pipelines_by_id([], _socket), do: %{}

  defp read_pipelines_by_id(ids, socket) do
    %{tenant_id: tenant_id, current_user: current_user} = socket.assigns

    query =
      Pipeline
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.select(pipeline_display_fields())

    case Ash.read(query, actor: current_user, tenant: tenant_id) do
      {:ok, pipelines} ->
        Map.new(pipelines, &{&1.id, &1})

      {:error, error} ->
        Logger.error(
          "Failed to read the pipelines of #{length(ids)} live executions for tenant #{tenant_id}: #{inspect(error)}"
        )

        %{}
    end
  end

  defp normalize_tenant_id(nil), do: nil
  defp normalize_tenant_id(<<_::128>> = binary_uuid), do: Ecto.UUID.cast!(binary_uuid)
  defp normalize_tenant_id(str) when is_binary(str), do: str

  # A live row joins `loaded_rows` too, trimmed to the page the stream keeps,
  # so `toggle_expand` finds it; a row the stream has but the list has not
  # cannot be expanded.
  defp insert_live_execution(socket, execution, bounds) do
    if execution_passes_filters?(execution, socket.assigns.pipelines_filters, bounds) do
      socket
      |> stream_insert(:pipeline_executions, execution, at: 0, limit: @page_size)
      |> update(:loaded_rows, &Enum.take([execution | &1], @page_size))
    else
      socket
    end
  end

  # Check if a pipeline execution passes all current filters (for real-time updates)
  defp execution_passes_filters?(execution, filters, bounds) do
    pipeline_name_terms = QueryBuilder.parse_or_terms(filters["pipeline_name"])
    host_terms = QueryBuilder.parse_or_terms(filters["host"])
    path_terms = QueryBuilder.parse_or_terms(filters["path"])

    # The list bounds its window on the UUIDv7 primary key; a live execution
    # has to clear the same bounds or a custom range that has already ended
    # keeps filling with rows the next reload drops.
    DatetimeHelpers.within_id_bounds?(Map.get(execution, :id), bounds) and
      pipeline_name_match?(execution, pipeline_name_terms) and
      host_match?(execution, host_terms) and
      exchange_id_match?(execution, filters["exchange_id"]) and
      method_match?(execution, filters["method"]) and
      status_match?(execution, filters["status"]) and
      path_match?(execution, path_terms) and
      source_match?(execution, filters["source"], filters["exchange_id"]) and
      EnvironmentTag.matches?(Map.get(execution, :environment_id), filters["environment"])
  end

  # Mirrors `apply_source_filter/3`.
  defp source_match?(_execution, _source, exchange_id) when exchange_id not in [nil, ""],
    do: true

  defp source_match?(execution, source, _exchange_id), do: source_match?(execution, source)

  defp source_match?(_execution, "all"), do: true

  defp source_match?(execution, "triggered"),
    do: Enum.any?(Triggers.run_url_prefixes(), &run_of?(execution, &1))

  defp source_match?(execution, "async"), do: run_of?(execution, AsyncRun.url_prefix())

  defp source_match?(execution, _traffic),
    do: not Enum.any?(run_prefixes(), &run_of?(execution, &1))

  defp run_of?(execution, prefix),
    do: String.starts_with?(Map.get(execution, :original_url) || "", prefix)

  # The URLs the proxy's own runs are recorded under: a trigger's (both of
  # its prefixes) and an Async step's. Traffic is every execution recorded
  # under none of them.
  defp run_prefixes, do: Triggers.run_url_prefixes() ++ [AsyncRun.url_prefix()]

  # Mirrors `apply_exchange_id_filter/2`, which matches exactly. An execution
  # recorded without an exchange carries nil and so matches no filter value,
  # the same way `nil == ^id` excludes it in the query — without this a live
  # execution was inserted into a view the next reload emptied.
  defp exchange_id_match?(_execution, exchange_id) when exchange_id in [nil, ""], do: true

  defp exchange_id_match?(execution, exchange_id) do
    to_string(Map.get(execution, :exchange_id) || "") == exchange_id
  end

  defp pipeline_name_match?(_execution, []), do: true

  defp pipeline_name_match?(execution, terms) do
    case execution.pipeline do
      nil ->
        false

      pipeline ->
        value = String.downcase(pipeline.name || "")
        Enum.any?(terms, fn term -> String.contains?(value, String.downcase(term)) end)
    end
  end

  defp host_match?(_execution, []), do: true

  defp host_match?(execution, terms) do
    value = String.downcase(QueryBuilder.url_path(execution.original_url))
    Enum.any?(terms, fn term -> String.contains?(value, String.downcase(term)) end)
  end

  # Unreachable today: `default_filters/0` has no "method" key and the form
  # offers no such field, so this always sees nil. Kept deliberately — but
  # note `apply_filters/2` has NO method clause, so wiring a method field into
  # the form without adding one there would drift the moment it shipped.
  defp method_match?(_execution, nil), do: true
  defp method_match?(_execution, ""), do: true

  defp method_match?(execution, method) do
    String.upcase(execution.method || "") == String.upcase(method)
  end

  defp status_match?(_execution, nil), do: true
  defp status_match?(_execution, ""), do: true
  defp status_match?(_execution, "all"), do: true

  # The form offers "error"; the query reads anything but "success" as a
  # failure, so both spellings a URL can carry mean `success == false` here.
  defp status_match?(execution, "success"), do: execution.success == true

  defp status_match?(execution, status) when status in ["error", "failure"],
    do: execution.success == false

  defp path_match?(_execution, []), do: true

  defp path_match?(execution, terms) do
    value = String.downcase(QueryBuilder.url_path(execution.original_url))
    Enum.any?(terms, fn term -> String.contains?(value, String.downcase(term)) end)
  end

  defp notify_parent(msg) do
    send(self(), {:pipeline_executions_tab, msg})
  end

  # Mirror the expanded rows in the URL. An empty set publishes "", which the
  # parent turns into a removal of the param.
  defp notify_row_expansion(expanded_rows) do
    value = ExpansionIds.to_param(expanded_rows)
    notify_parent({:url_params_changed, %{@expanded_param => value}})
    :ok
  end

  # Keeps `expanded_rows` to the ids actually on the page and publishes the
  # pruned set, so the URL mirrors the visible table instead of accumulating
  # ids from earlier pages and filters.
  defp sync_expanded_rows(socket, executions) do
    loaded = MapSet.new(executions, &to_string(&1.id))
    expanded = ExpansionIds.resolve(socket.assigns.expanded_rows, loaded)
    page = socket.assigns.pipelines_page

    notify_parent(
      {:url_params_changed,
       %{
         @expanded_param => ExpansionIds.to_param(expanded),
         @page_param => if(page > 1, do: to_string(page), else: "")
       }}
    )

    socket =
      socket
      |> assign(:expanded_rows, expanded)
      # Toggling has to re-insert the row into the stream, which is cheaper from
      # the page already in memory than from a fresh single-row query.
      |> assign(:loaded_rows, executions)
      |> update(:changes, &Map.take(&1, MapSet.to_list(expanded)))

    # A row expanded from the URL (a reload, a shared link) reads its changes
    # here, before the stream reset renders it.
    executions
    |> Enum.filter(&MapSet.member?(expanded, to_string(&1.id)))
    |> Enum.reject(&Map.has_key?(socket.assigns.changes, to_string(&1.id)))
    |> Enum.reduce(socket, &put_changes(&2, &1))
  end

  # An execution recorded without an exchange has nothing to show there; its
  # row keeps the steps and details at full width.
  defp put_changes(socket, %{exchange_id: nil}), do: socket

  defp put_changes(socket, execution) do
    update(
      socket,
      :changes,
      &Map.put(&1, to_string(execution.id), load_changes(socket, execution))
    )
  end

  # What the pipelines changed on the execution's exchange, as the Pipeline
  # Executions modal shows it: the exchange is read as the viewer
  # (`load_exchange/2`), then `ExchangeChanges.build/3` over
  # every execution recorded for it, so the view is the net effect of all the
  # pipelines that ran, not just this row's.
  defp load_changes(socket, execution) do
    case load_exchange(socket, execution.exchange_id) do
      {:ok, exchange} ->
        %{tenant_id: tenant_id} = socket.assigns

        # Masked by the tenant's lists for every viewer, as the monitor's
        # Changes panel is (`ExchangeChanges` moduledoc): the answer is kept
        # in `:changes` and would outlive an unmask permission.
        ExchangeChanges.build(exchange, exchange_executions(socket, execution), tenant_id)

      state ->
        %{state: state, pipeline_count: 1}
    end
  end

  # Every execution recorded for the execution's exchange, with the fields
  # `ExchangeChanges.build/3` reads. `pipeline_executions` is partitioned and
  # refuses a read by `exchange_id` alone; an execution is written at or
  # after its exchange, so the exchange's own id is the floor (as the
  # monitor's Pipeline Executions modal reads them).
  defp exchange_executions(socket, execution) do
    exchange_id = execution.exchange_id

    PipelineExecution
    |> Ash.Query.filter(id >= ^TrafficQuery.id_floor_for(exchange_id))
    |> Ash.Query.filter(exchange_id == ^exchange_id)
    |> Ash.Query.select([
      :id,
      :tenant_id,
      :exchange_id,
      :pipeline_id,
      :original_url,
      :transformed_url,
      :summary
    ])
    # The panel names the pipeline whose step answered.
    |> Ash.Query.load(pipeline: [:name])
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id)
    |> case do
      {:ok, [_ | _] = executions} ->
        executions

      {:ok, []} ->
        [execution]

      {:error, error} ->
        Logger.error(
          "Failed to read the pipeline executions of exchange #{exchange_id}: #{inspect(error)}"
        )

        [execution]
    end
  end

  # The exchange an execution belongs to, read the way the monitor reads an
  # expanded row (`Ash.get/3` as the viewer, in the tenant). `:gone` once
  # retention has removed it.
  defp load_exchange(_socket, nil), do: :gone

  defp load_exchange(socket, exchange_id) do
    case Ash.get(HttpExchange, exchange_id,
           actor: socket.assigns.current_user,
           tenant: socket.assigns.tenant_id
         ) do
      {:ok, exchange} ->
        {:ok, exchange}

      {:error, error} ->
        if not_found?(error) do
          Logger.info("Exchange #{exchange_id} of a pipeline execution is no longer stored")
          :gone
        else
          Logger.error(
            "Failed to read exchange #{exchange_id} of a pipeline execution: #{inspect(error)}"
          )

          :error
        end
    end
  end

  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &not_found?/1)
  defp not_found?(_error), do: false

  # Data loading functions

  defp load_pipeline_executions(socket) do
    socket = assign(socket, :loading, true)
    page = socket.assigns.pipelines_page
    per_page = socket.assigns.executions_per_page
    filters = socket.assigns.pipelines_filters
    tenant_id = socket.assigns.tenant_id

    {from_date, to_date} = effective_date_range(socket)

    # When column filters are active, cap the scan window to prevent slow scans
    {capped_from_date, scan_capped_from, scan_cap_limit} =
      ScanCap.maybe_tighten_date_range(
        from_date,
        to_date,
        [
          table: "pipeline_executions",
          active_filter_count: count_active_filters(filters)
        ],
        tenant_id
      )

    {all_results, socket} =
      case load_pipeline_list(socket,
             page: page,
             per_page: per_page,
             window: {capped_from_date, to_date}
           ) do
        {:ok, results} ->
          {results, socket}

        {:error, :timeout} ->
          {[],
           push_event(socket, "notification", %{
             type: "error",
             message:
               "Pipeline executions query timed out. Try a shorter time range or fewer filters."
           })}

        {:error, _reason} ->
          {[],
           push_event(socket, "notification", %{
             type: "error",
             message: "Failed to load pipeline executions. Please try again."
           })}
      end

    {executions, has_next_page} = PaginationHelpers.sentinel_pagination(all_results, per_page)

    # The page can come from the URL, so it may point past the end once rows
    # have aged out of the window or a link was shared. The list has no total
    # count, so only an empty page past the first pays for one, to find the
    # last page and show it rather than an empty table.
    last_page = if executions == [] and page > 1, do: last_page(socket, per_page)

    if last_page && last_page < page do
      socket |> assign(:pipelines_page, last_page) |> load_pipeline_executions()
    else
      socket
      |> assign(:scan_capped_to, ScanCap.searched_to(to_date))
      |> finish_load(executions, has_next_page, scan_capped_from, scan_cap_limit)
    end
  end

  defp finish_load(socket, executions, has_next_page, scan_capped_from, scan_cap_limit) do
    # Prune the expanded rows to this page and republish them BEFORE the stream
    # reset below, so the URL mirrors what is on screen.
    socket = sync_expanded_rows(socket, executions)

    socket
    |> assign(:loading, false)
    |> assign(:has_next_page, has_next_page)
    |> assign(:scan_capped_from, scan_capped_from)
    |> assign(:scan_cap_limit, scan_cap_limit)
    |> stream(:pipeline_executions, executions, reset: true)
    |> load_counts()
  end

  # How many executions each quick filter leaves, within the filters other
  # than Status. The list itself has no total: this reads only the newest
  # rows, up to the tenant's scan limit, in a task the list does not wait for.
  defp load_counts(%{assigns: %{tenant_id: tenant_id, current_user: user}} = socket)
       when is_nil(tenant_id) or is_nil(user),
       do: socket

  defp load_counts(socket) do
    if connected?(socket) do
      %{tenant_id: tenant_id, current_user: user, pipelines_filters: filters} = socket.assigns
      window = effective_date_range(socket)
      # The task's closure holds what the query needs, not the socket.
      scope = %{assigns: Map.take(socket.assigns, [:tenant_id, :paused_at])}
      pdict = SettingsCache.instance_pdict_entries()

      start_async(socket, :counts, fn ->
        Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
        fetch_counts(scope, window, Map.put(filters, "status", "all"), tenant_id, user)
      end)
    else
      socket
    end
  end

  defp fetch_counts(scope, {from_date, to_date}, filters, tenant_id, user) do
    {from_date, _capped_from, cap_limit} =
      ScanCap.maybe_tighten_date_range(
        from_date,
        to_date,
        [table: "pipeline_executions", active_filter_count: 1],
        tenant_id
      )

    {from_id, to_id} = DatetimeHelpers.id_bounds({from_date, to_date})

    aggregates = [
      Aggregate.new!(PipelineExecution, :all, :count, []),
      Aggregate.new!(PipelineExecution, :error, :count,
        query: [filter: Ash.Expr.expr(success == false)]
      )
    ]

    scope
    |> window_query(from_id, to_id)
    |> apply_filters(filters)
    |> Ash.aggregate(aggregates, actor: user, tenant: tenant_id, timeout: 5_000)
    |> case do
      {:ok, counts} ->
        %{all: counts.all || 0, error: counts.error || 0, cap_limit: cap_limit}

      {:error, error} ->
        Logger.error(
          "Failed to count the pipeline executions of tenant #{tenant_id}: #{inspect(error)}"
        )

        %{}
    end
  end

  defp schedule_recount(%{assigns: %{recount_scheduled: true}} = socket), do: socket

  defp schedule_recount(socket) do
    send_update_after(socket.assigns.myself, %{recount: true}, @recount_ms)
    assign(socket, :recount_scheduled, true)
  end

  defp load_pipeline_list(socket, opts) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    page = Keyword.get(opts, :page, socket.assigns.pipelines_page)
    per_page = Keyword.get(opts, :per_page, socket.assigns.executions_per_page)
    filters = Keyword.get(opts, :filters, socket.assigns.pipelines_filters)
    window = Keyword.get(opts, :window, effective_date_range(socket))
    {from_id, to_id} = DatetimeHelpers.id_bounds(window)

    if tenant_id && current_user do
      # One row past the page is read as the sentinel that says a next page
      # exists. The offset is still counted in whole pages: counting it with the
      # sentinel included skipped a row at the top of every page after the
      # first.
      offset = (page - 1) * per_page

      query =
        socket
        |> window_query(from_id, to_id)
        |> Ash.Query.select(pipeline_execution_display_fields())
        |> Ash.Query.load(pipeline: pipeline_display_fields())
        |> apply_filters(filters)
        |> Ash.Query.offset(offset)
        |> Ash.Query.limit(per_page + 1)

      case Ash.read(query, actor: current_user, tenant: tenant_id, timeout: 5_000) do
        {:ok, executions} ->
          Logger.info("Loaded #{length(executions)} pipeline executions for page #{page}")
          # A pipeline deleted since keeps the name its versions last
          # recorded; the client's plan is named for the details.
          {:ok,
           executions
           |> DeletedNames.put_on_executions(tenant_id)
           |> RecordedClient.put_plan_names(tenant_id)
           |> put_environments(socket)}

        {:error, %Ash.Error.Invalid{errors: errors} = reason} ->
          if Enum.any?(errors, &match?(%Ash.Error.Invalid.Timeout{}, &1)) do
            Logger.error("Pipeline executions query timed out after 5s: #{inspect(reason)}")
            {:error, :timeout}
          else
            Logger.error("Failed to load pipeline executions: #{inspect(reason)}")
            {:error, :query_failed}
          end

        {:error, error} ->
          Logger.error("Failed to load pipeline executions: #{inspect(error)}")
          {:error, :query_failed}
      end
    else
      {:ok, []}
    end
  rescue
    e ->
      Logger.error("Failed to load pipeline executions: #{inspect(e)}")
      {:error, :query_failed}
  end

  defp window_query(socket, from_id, to_id) do
    PipelineExecution
    |> Ash.Query.for_read(:executions_in_window, %{
      tenant_id: socket.assigns.tenant_id,
      from_id: from_id,
      to_id: to_id
    })
    |> FrozenWindow.apply_ceiling(socket.assigns[:paused_at])
  end

  # The last page holding a row under the current filters and window, or 1
  # when there are none. Counts over the same bounds `load_pipeline_list/2` reads.
  defp last_page(socket, per_page) do
    {from_date, to_date} = effective_date_range(socket)

    {capped_from_date, _scan_capped_from, _limit} =
      ScanCap.maybe_tighten_date_range(
        from_date,
        to_date,
        [
          table: "pipeline_executions",
          active_filter_count: count_active_filters(socket.assigns.pipelines_filters)
        ],
        socket.assigns.tenant_id
      )

    {from_id, to_id} = DatetimeHelpers.id_bounds({capped_from_date, to_date})
    tenant_id = socket.assigns.tenant_id

    query =
      socket
      |> window_query(from_id, to_id)
      |> apply_filters(socket.assigns.pipelines_filters)

    case Ash.count(query, actor: socket.assigns.current_user, tenant: tenant_id, timeout: 5_000) do
      {:ok, count} ->
        max(ceil(count / per_page), 1)

      {:error, error} ->
        Logger.error("Failed to count pipeline executions for the last page: #{inspect(error)}")
        1
    end
  end

  defp apply_filters(query, filters) do
    query
    |> apply_pipeline_name_filter(filters["pipeline_name"])
    |> apply_host_filter(filters["host"])
    |> apply_exchange_id_filter(filters["exchange_id"])
    |> apply_status_filter(filters["status"])
    |> apply_path_filter(filters["path"])
    |> apply_source_filter(filters["source"], filters["exchange_id"])
    |> QueryBuilder.apply_environment_filter(filters["environment"])
  end

  # Trigger runs are recorded under `Triggers.run_url_prefixes/0`, Async
  # steps' runs under `AsyncRun.url_prefix/0`; Started by Traffic leaves
  # both out, Trigger and Async step keep only theirs. An exchange ID names
  # its executions whichever of them is selected (a link from a run's
  # exchange needs no choice). All, the default, applies no filter.
  defp apply_source_filter(query, _source, exchange_id) when exchange_id not in [nil, ""],
    do: query

  defp apply_source_filter(query, source, _exchange_id), do: apply_source_filter(query, source)

  defp apply_source_filter(query, "all"), do: query

  defp apply_source_filter(query, "triggered") do
    [current, before] = Enum.map(Triggers.run_url_prefixes(), &(&1 <> "%"))
    Ash.Query.filter(query, like(original_url, ^current) or like(original_url, ^before))
  end

  defp apply_source_filter(query, "async"),
    do: Ash.Query.filter(query, like(original_url, ^(AsyncRun.url_prefix() <> "%")))

  defp apply_source_filter(query, _traffic) do
    [triggered, triggered_before, async] = Enum.map(run_prefixes(), &(&1 <> "%"))

    Ash.Query.filter(
      query,
      is_nil(original_url) or
        (not like(original_url, ^triggered) and not like(original_url, ^triggered_before) and
           not like(original_url, ^async))
    )
  end

  defp apply_pipeline_name_filter(query, nil), do: query
  defp apply_pipeline_name_filter(query, ""), do: query

  defp apply_pipeline_name_filter(query, pipeline_name) do
    terms = QueryBuilder.parse_or_terms(pipeline_name)

    case terms do
      [] ->
        query

      [term] ->
        escaped = QueryBuilder.escape_like_pattern(term)
        Ash.Query.filter(query, exists(pipeline, ilike(name, ^"%#{escaped}%")))

      [first | rest] ->
        escaped_first = QueryBuilder.escape_like_pattern(first)
        initial = expr(exists(pipeline, ilike(name, ^"%#{escaped_first}%")))

        combined =
          Enum.reduce(rest, initial, fn term, acc ->
            escaped = QueryBuilder.escape_like_pattern(term)
            expr(^acc or exists(pipeline, ilike(name, ^"%#{escaped}%")))
          end)

        Ash.Query.filter(query, ^combined)
    end
  end

  defp apply_host_filter(query, nil), do: query
  defp apply_host_filter(query, ""), do: query

  defp apply_host_filter(query, host) do
    apply_url_filter(query, host)
  end

  defp apply_exchange_id_filter(query, nil), do: query
  defp apply_exchange_id_filter(query, ""), do: query

  defp apply_exchange_id_filter(query, exchange_id) do
    Ash.Query.filter(query, exchange_id == ^exchange_id)
  end

  defp apply_status_filter(query, nil), do: query
  defp apply_status_filter(query, ""), do: query
  defp apply_status_filter(query, "all"), do: query

  defp apply_status_filter(query, status) do
    success = status == "success"
    Ash.Query.filter(query, success == ^success)
  end

  defp apply_path_filter(query, nil), do: query
  defp apply_path_filter(query, ""), do: query

  defp apply_path_filter(query, path) do
    apply_url_filter(query, path)
  end

  # On the URL without its query string, whose values the rows show masked:
  # a filter that read them would tell a guess right from wrong.
  defp apply_url_filter(query, terms) do
    QueryBuilder.apply_url_path_filter(
      query,
      QueryBuilder.parse_or_terms(terms),
      Ash.Expr.ref(:original_url)
    )
  end

  # Time range helpers

  # The window the list covers, as absolute instants. See
  # `DatetimeHelpers.window/6` for what used to go wrong here.
  defp effective_date_range(socket) do
    DatetimeHelpers.window(
      socket.assigns.pipelines_time_range,
      socket.assigns.date_from,
      socket.assigns.date_to,
      socket.assigns.timezone,
      socket.assigns[:paused_at],
      5,
      socket.assigns.time_anchor
    )
  end

  # Field selection helpers - only load fields needed for display
  defp pipeline_execution_display_fields do
    [
      :id,
      :tenant_id,
      :pipeline_id,
      :pipeline_revision,
      :exchange_id,
      :request_id,
      :method,
      :original_url,
      :transformed_url,
      :conditions_matched,
      :summary,
      :execution_time_us,
      :reductions,
      :outside_us,
      :outside_kinds,
      :success,
      :error_message,
      :status_code,
      :client_ref,
      :client_name,
      :usage_plan_id,
      :environment_id,
      :inserted_at
    ]
  end

  # Read once per tenant: the parent updates this component on every render.
  defp assign_environments(socket) do
    tenant_id = socket.assigns.tenant_id

    if socket.assigns[:environments_tenant_id] == tenant_id do
      socket
    else
      environments = EnvironmentTag.load(tenant_id, socket.assigns.current_user)

      # The filter offers what requests may run in (`EnvironmentTag.stages/2`);
      # a row names whichever it ran in.
      socket
      |> assign(:environments_tenant_id, tenant_id)
      |> assign(:environment_names, environments)
      |> assign(
        :environments,
        if(EnvironmentTag.licensed?(),
          do: environments,
          else: Enum.filter(environments, & &1.builtin)
        )
      )
    end
  end

  # The Environment line of an expanded row, from the list read above.
  defp put_environments(executions, socket) do
    EnvironmentTag.put_environments(executions, socket.assigns.environment_names)
  end

  defp pipeline_display_fields do
    [:id, :name, :priority, :description]
  end
end
