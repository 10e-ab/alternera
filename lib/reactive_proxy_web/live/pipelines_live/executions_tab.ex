defmodule ReactiveProxyWeb.PipelinesLive.ExecutionsTab do
  @moduledoc """
  LiveComponent for the Executions tab on the Pipelines page.

  Displays pipeline execution history with filtering, pagination, and details view.
  This component owns its data, filters, and pagination - the parent only
  handles routing real-time StreamBuffer batches and URL synchronization.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query
  import Ash.Expr

  alias ReactiveProxy.MaskingAccess
  alias ReactiveProxy.Pipelines.PipelineExecution
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Proxy.TrafficQuery
  alias ReactiveProxy.Search.QueryBuilder
  alias ReactiveProxyWeb.Components.ExchangeChanges
  alias ReactiveProxyWeb.Live.Shared.ExpansionIds
  alias ReactiveProxyWeb.Live.Shared.FrozenWindow
  alias ReactiveProxyWeb.ProxyMonitor.PaginationHelpers
  alias ReactiveProxyWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias ReactiveProxyWeb.ProxyMonitor.Shared.ScanCap

  import ReactiveProxyWeb.Components.PipelineExecutionComponents,
    only: [pipeline_executions_table: 1]

  @page_size 20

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
     |> assign(:pipelines_custom_range, false)
     |> assign(:pipelines_filters, default_filters())
     |> assign(:pipelines_active_filter_count, 0)
     |> assign(:loading, false)
     |> assign(:filter_errors, %{})
     |> assign(:filters_collapsed, false)
     |> assign(:expanded_rows, MapSet.new())
     |> assign(:loaded_rows, [])
     # Per execution id, the exchange read for the body before / after the
     # pipelines: `{:ok, exchange}`, `:gone` or `:error`. Read when the user asks
     # (`toggle_body_views`), pruned to the page on every load.
     |> assign(:body_views, %{})
     # Per expanded execution id, what the pipelines changed on its exchange
     # (`ExchangeChanges.t()`): read when the row expands, dropped when it
     # collapses or leaves the page. Collapsed rows read nothing.
     |> assign(:changes, %{})
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     |> assign(:scan_capped_from, nil)
     |> assign(:scan_cap_limit, nil)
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
     |> assign(:pipelines_custom_range, true)}
  end

  def update(%{set_time_range: time_range}, socket) do
    {:ok,
     socket
     |> assign(:pipelines_time_range, time_range)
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

  # The body before and after the pipelines for an execution with a body
  # transformation: the exchange is read on demand, the first click loads it
  # and the second drops it. The row is re-inserted so it re-renders.
  def handle_event("toggle_body_views", %{"id" => execution_id}, socket) do
    case find_execution(socket, execution_id) do
      nil ->
        {:noreply, socket}

      execution ->
        body_views =
          if Map.has_key?(socket.assigns.body_views, execution_id) do
            Map.delete(socket.assigns.body_views, execution_id)
          else
            Map.put(
              socket.assigns.body_views,
              execution_id,
              load_body_exchange(socket, execution.exchange_id)
            )
          end

        {:noreply,
         socket
         |> assign(:body_views, body_views)
         |> stream_insert(:pipeline_executions, execution)}
    end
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
      "path" => Map.get(filters, "path", "")
    }

    active_count = count_active_filters(normalized_filters)

    # Notify the parent for URL sync before loading: the load republishes the
    # page, and sending the filters first puts them and the dropped page into
    # one patch instead of two.
    notify_parent(
      {:url_params_changed,
       normalized_filters |> filters_to_url_params() |> Map.put(@page_param, "")}
    )

    socket =
      socket
      |> assign(:pipelines_filters, normalized_filters)
      |> assign(:pipelines_active_filter_count, active_count)
      |> assign(:pipelines_page, 1)
      |> load_pipeline_executions()

    {:noreply, socket}
  end

  def handle_event("clear_executions_filters", _params, socket) do
    {:noreply, do_clear_pipelines_filters(socket)}
  end

  def handle_event("change_executions_time_range", %{"time_range" => "custom"}, socket) do
    socket =
      socket
      |> assign(:pipelines_time_range, :custom)
      |> assign(:pipelines_custom_range, true)

    notify_parent({:url_params_changed, %{"time_range" => "custom"}})

    {:noreply, socket}
  end

  def handle_event("change_executions_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = String.to_integer(time_range_str)

    notify_parent({:url_params_changed, %{"time_range" => time_range_str, @page_param => ""}})

    socket =
      socket
      |> assign(:pipelines_time_range, time_range)
      |> assign(:pipelines_custom_range, false)
      |> assign(:pipelines_page, 1)
      |> load_pipeline_executions()

    {:noreply, socket}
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

  # Private functions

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
      "path" => ""
    }
  end

  defp count_active_filters(filters) do
    filters
    |> Enum.count(fn
      {"status", "all"} -> false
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
      "pipelines_path" => filters["path"]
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

  defp process_pipeline_batch(socket, batch) do
    tenant_id = socket.assigns.tenant_id

    # Process each message in the batch
    Enum.reduce(batch.messages, socket, fn message, acc_socket ->
      case message do
        {:pipeline_execution, execution} ->
          # Verify tenant isolation and load pipeline relationship
          execution_tenant_id = normalize_tenant_id(execution.tenant_id)
          current_tenant_id = normalize_tenant_id(tenant_id)

          if not is_nil(current_tenant_id) and execution_tenant_id == current_tenant_id do
            # Load the pipeline relationship for proper display
            current_user = acc_socket.assigns.current_user

            execution_with_pipeline =
              load_execution_with_pipeline(execution, tenant_id, current_user)

            handle_pipeline_execution(acc_socket, execution_with_pipeline)
          else
            acc_socket
          end

        _ ->
          acc_socket
      end
    end)
  end

  defp load_execution_with_pipeline(execution, tenant_id, current_user) do
    case ReactiveProxy.Pipelines.get_execution(execution.id,
           actor: current_user,
           tenant: tenant_id,
           load: [:pipeline]
         ) do
      {:ok, loaded_execution} ->
        loaded_execution

      _ ->
        # Fall back to the original execution if loading fails
        execution
    end
  end

  defp normalize_tenant_id(nil), do: nil
  defp normalize_tenant_id(<<_::128>> = binary_uuid), do: Ecto.UUID.cast!(binary_uuid)
  defp normalize_tenant_id(str) when is_binary(str), do: str

  defp handle_pipeline_execution(socket, execution) do
    if socket.assigns.paused do
      assign(socket, :pending_updates, socket.assigns.pending_updates + 1)
    else
      # Only stream updates when on page 1 - otherwise just count new executions
      if socket.assigns.pipelines_page == 1 do
        # Check if execution passes current filters before inserting
        if execution_passes_filters?(
             execution,
             socket.assigns.pipelines_filters,
             DatetimeHelpers.id_bounds(effective_date_range(socket))
           ) do
          stream_insert(socket, :pipeline_executions, execution, at: 0, limit: @page_size)
        else
          socket
        end
      else
        # Not on page 1 - just increment the new executions counter
        update(socket, :new_executions_count, &(&1 + 1))
      end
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
      path_match?(execution, path_terms)
  end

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
    value = String.downcase(execution.original_url || "")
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
    value = String.downcase(execution.original_url || "")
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
      |> update(:body_views, &Map.take(&1, MapSet.to_list(loaded)))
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
  # Executions modal shows it: the exchange is read the way the body views
  # read it (`load_body_exchange/2`), then `ExchangeChanges.build/3` over
  # every execution recorded for it, so the view is the net effect of all the
  # pipelines that ran, not just this row's.
  defp load_changes(socket, execution) do
    case load_body_exchange(socket, execution.exchange_id) do
      {:ok, exchange} ->
        %{current_user: user, tenant_id: tenant_id} = socket.assigns

        ExchangeChanges.build(
          exchange,
          exchange_executions(socket, execution),
          MaskingAccess.scope(user, tenant_id)
        )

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
      :original_url,
      :transformed_url,
      :summary
    ])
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

  # An execution on the page: from the last load, or (one inserted live)
  # read by id.
  defp find_execution(socket, execution_id) do
    case Enum.find(socket.assigns.loaded_rows, &(to_string(&1.id) == execution_id)) do
      nil ->
        case ReactiveProxy.Pipelines.get_execution(execution_id,
               actor: socket.assigns.current_user,
               tenant: socket.assigns.tenant_id,
               load: [:pipeline]
             ) do
          {:ok, execution} ->
            execution

          {:error, error} ->
            Logger.warning(
              "Pipeline execution #{execution_id} could not be read: #{inspect(error)}"
            )

            nil
        end

      execution ->
        execution
    end
  end

  # The exchange an execution belongs to, read the way the monitor reads an
  # expanded row (`Ash.get/3` as the viewer, in the tenant). `:gone` once
  # retention has removed it.
  defp load_body_exchange(_socket, nil), do: :gone

  defp load_body_exchange(socket, exchange_id) do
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
      finish_load(socket, executions, has_next_page, scan_capped_from, scan_cap_limit)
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
          {:ok, executions}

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
    QueryBuilder.apply_or_ilike_filter(query, QueryBuilder.parse_or_terms(host), :original_url)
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
    QueryBuilder.apply_or_ilike_filter(query, QueryBuilder.parse_or_terms(path), :original_url)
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
      5
    )
  end

  # Field selection helpers - only load fields needed for display
  defp pipeline_execution_display_fields do
    [
      :id,
      :tenant_id,
      :pipeline_id,
      :exchange_id,
      :request_id,
      :method,
      :original_url,
      :transformed_url,
      :conditions_matched,
      :summary,
      :execution_time_us,
      :success,
      :error_message,
      :inserted_at
    ]
  end

  defp pipeline_display_fields do
    [:id, :name, :priority, :description]
  end
end
