defmodule AlterneraWeb.Tests.ExecutionsTab do
  @moduledoc """
  LiveComponent for viewing test execution history.
  Shows all test executions (mocks, spies, probes) with filtering and details.
  """

  use AlterneraWeb, :live_component
  require Logger
  require Ash.Expr
  require Ash.Query
  import AlterneraWeb.Components.ExecutionModeBadge
  import AlterneraWeb.NotificationHelpers
  alias Alternera.StreamTypes
  alias Alternera.Testing.AssertionHelpers
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestDisplayMasking
  alias Alternera.Testing.TestExecution
  alias AlterneraWeb.Components.TestExecutionComponents
  alias AlterneraWeb.Live.Shared.ExpansionIds
  alias AlterneraWeb.Periods
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.{DatetimeHelpers, FormatHelpers}
  alias AlterneraWeb.Workbench
  alias Ash.Query.Aggregate

  @page_size 50

  # URL param carrying this tab's expanded rows, so an expanded execution
  # survives tab switches, navigation away and back, and reloads. Published
  # through the parent's generic `{:row_expansion_changed, key, set}` channel
  # (the same one TestsListTab uses for `tests_row_expanded`) — that handler
  # merges a single key, drops it when empty, and skips identical patches.
  @expanded_param "tests_exec_expanded"

  # URL params carrying the filters and the page. Every name is the tab's own:
  # the tests list filters on `tests_type`, and this tab once shared it, so
  # each tab's Type filter narrowed the other after a tab switch. The parent
  # drops exactly these before merging a change (`@url_param_keys`).
  @type_param "tests_exec_type"
  @page_param "tests_exec_page"
  @url_param_keys ~w(
    tests_result tests_exec_type tests_exec_name tests_exec_page
    time_range date_from date_to time_at
  )

  @doc "The URL params this tab owns, which the parent replaces on every change."
  def url_param_keys, do: @url_param_keys

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:total_count, 0)
     # How many executions each result has within the other filters (`all`
     # in all), told to the page for its quick filters.
     |> assign(:result_counts, %{})
     |> assign(:displayed_count, 0)
     |> assign(:current_page, 1)
     |> assign(:per_page, @page_size)
     |> assign(:total_pages, 0)
     |> assign(:paused, false)
     |> assign(:paused_at, nil)
     |> assign(:pending_updates, 0)
     |> assign(:new_executions_count, 0)
     |> assign(:expanded_rows, MapSet.new())
     |> assign(:filters, %{
       "result" => "all",
       "type" => "all",
       "test_name" => ""
     })
     |> assign(:active_filter_count, 0)
     |> assign(:filter_errors, %{})
     |> assign(:time_range, 60)
     |> assign(:time_anchor, nil)
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     |> stream(:executions, [], reset: true)}
  end

  def update(%{execution_batch: batch}, socket) do
    # Handle batched test executions forwarded from the parent LiveView
    {:ok, process_execution_batch(socket, batch)}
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
        {:ok, socket |> assign(:pending_updates, 0) |> load_executions()}

      # Moved to a different frozen window (a shared link, or history): the
      # rows on screen belong to the anchor we just left
      paused and was_paused and new_anchor != previous_anchor ->
        {:ok, load_executions(socket)}

      true ->
        {:ok, socket}
    end
  end

  # A quick filter in the page's sidebar, which is the Result filter.
  def update(%{show_only: kind}, socket),
    do: {:ok, put_filters(socket, Map.put(socket.assigns.filters, "result", kind))}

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

  def update(%{set_time_range: :custom}, socket) do
    {date_from, date_to} =
      FilterHelpers.default_custom_date_range(
        socket.assigns.date_from,
        socket.assigns.date_to,
        socket.assigns.timezone
      )

    filter_errors =
      FilterHelpers.validate_date_range_fields(socket.assigns.filter_errors, date_from, date_to)

    socket =
      socket
      |> assign(:time_range, :custom)
      |> assign(:time_anchor, nil)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)
      |> assign(:current_page, 1)

    socket =
      if map_size(filter_errors) == 0,
        do: socket |> load_executions() |> notify_url_params_change(),
        else: socket

    {:ok, socket}
  end

  def update(%{set_time_range: time_range}, socket) do
    socket =
      socket
      |> assign(:time_range, time_range)
      |> assign(:time_anchor, nil)
      |> assign(:filter_errors, %{})
      |> assign(:current_page, 1)
      |> load_executions()
      |> notify_url_params_change()

    {:ok, socket}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:id, assigns[:id])
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:current_user, assigns.current_user)
      |> assign_masking_scope(assigns.current_user, assigns.tenant_id)
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:probes_enabled, assigns[:probes_enabled] || false)
      |> assign(:url_params, assigns[:url_params] || %{})

    socket =
      if socket.assigns.initialized do
        socket
      else
        socket =
          socket
          |> assign(:initialized, true)
          |> assign(:paused, assigns[:initial_paused] || false)
          |> assign(:paused_at, assigns[:paused_at])
          |> apply_url_params(assigns[:url_params] || %{})

        requested_page = socket.assigns.current_page

        if map_size(socket.assigns.filter_errors) == 0 do
          socket
          |> load_executions()
          |> notify_if_page_clamped(requested_page)
        else
          socket
        end
      end

    {:ok, socket}
  end

  # The scope the viewer is shown an execution's recorded values under
  # (`TestDisplayMasking`). The rows in the stream are the records; what a
  # row renders of them passes this scope first. Read when the viewer or the
  # tenant changes, not on every update of the tab.
  defp assign_masking_scope(socket, current_user, tenant_id) do
    viewer = {current_user && Map.get(current_user, :id), tenant_id}

    if socket.assigns[:masking_viewer] == viewer do
      socket
    else
      socket
      |> assign(:masking_viewer, viewer)
      |> assign(:masking_scope, TestDisplayMasking.scope(current_user, tenant_id))
    end
  end

  # Apply URL params to socket assigns on init
  defp apply_url_params(socket, params) do
    # Read filters from URL params (using tests_ prefix for consistency)
    filters = %{
      "result" => params["tests_result"] || "all",
      "type" => params[@type_param] || "all",
      "test_name" => params["tests_exec_name"] || ""
    }

    time_range = DatetimeHelpers.parse_time_range(params["time_range"], 60)
    timezone = socket.assigns.timezone

    {date_from, date_to} =
      if time_range == :custom do
        FilterHelpers.default_custom_date_range(
          params["date_from"] || "",
          params["date_to"] || "",
          timezone
        )
      else
        {params["date_from"] || "", params["date_to"] || ""}
      end

    filter_errors =
      if time_range == :custom do
        FilterHelpers.validate_date_range_fields(%{}, date_from, date_to)
      else
        %{}
      end

    socket
    |> assign(:filters, filters)
    |> assign(:active_filter_count, count_active_filters(filters))
    |> assign(:time_range, time_range)
    |> assign(:time_anchor, Periods.parse_anchor(time_range, params["time_at"], timezone))
    |> assign(:date_from, date_from)
    |> assign(:date_to, date_to)
    |> assign(:filter_errors, filter_errors)
    # Read once at init, so the short ids the URL carries are still short here;
    # sync_expanded_rows resolves them against the first page it loads.
    |> assign(:expanded_rows, ExpansionIds.parse(params[@expanded_param]))
    |> assign(:current_page, parse_page(params[@page_param]))
  end

  defp parse_page(value) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page > 1 -> page
      _ -> 1
    end
  end

  defp parse_page(_value), do: 1

  # A page read from the URL may point past the end; `load_executions/1`
  # shows the last page instead, and the URL is corrected to match.
  defp notify_if_page_clamped(socket, requested_page) do
    if socket.assigns.current_page == requested_page do
      socket
    else
      notify_url_params_change(socket)
    end
  end

  # Notify parent to update URL params
  defp notify_url_params_change(socket) do
    params = build_url_params(socket)
    send(self(), {:executions_tab, {:update_url_params, params}})
    socket
  end

  # Mirror the expanded rows in the URL. Kept off the `update_url_params`
  # channel on purpose: that handler drops every filter key this tab owns and
  # re-merges only what the message carries, so a partial map would wipe the
  # filters out of the URL.
  defp notify_row_expansion(expanded_rows) do
    send(self(), {:row_expansion_changed, @expanded_param, expanded_rows})
    :ok
  end

  defp build_url_params(socket) do
    filters = socket.assigns.filters
    time_range = socket.assigns.time_range

    %{}
    |> maybe_put_param("tests_result", filters["result"], "all")
    |> maybe_put_param(@type_param, filters["type"], "all")
    |> maybe_put_param("tests_exec_name", filters["test_name"], "")
    |> maybe_put_param("time_range", format_time_range(time_range), "60")
    |> maybe_put_param("date_from", socket.assigns.date_from, "")
    |> maybe_put_param("date_to", socket.assigns.date_to, "")
    |> maybe_put_param("time_at", Periods.to_param(socket.assigns.time_anchor), "")
    |> maybe_put_param(@page_param, to_string(socket.assigns.current_page), "1")
  end

  defp format_time_range(range) when is_atom(range), do: Atom.to_string(range)
  defp format_time_range(val) when is_integer(val), do: to_string(val)
  defp format_time_range(_), do: "60"

  defp maybe_put_param(params, _key, value, default)
       when value == default or value == "" or is_nil(value) do
    params
  end

  defp maybe_put_param(params, key, value, _default), do: Map.put(params, key, value)

  defp load_executions(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    filters = socket.assigns.filters
    page = socket.assigns.current_page
    per_page = socket.assigns.per_page
    timezone = socket.assigns.timezone

    # Calculate date range from time_range assigns
    {from_date, to_date} = calculate_date_range(socket, timezone)

    try do
      # Only load calculations needed for display, not full :test association
      # This significantly reduces memory usage per execution
      query =
        TestExecution
        |> Ash.Query.load([:test_name, :test_type])
        |> Ash.Query.sort(id: :desc)
        |> apply_execution_filters(filters)
        |> filter_by_time_range(from_date, to_date)

      # One count per result, the list's own total among them
      {:ok, result_counts} =
        TestExecution
        |> apply_execution_filters(Map.put(filters, "result", "all"))
        |> filter_by_time_range(from_date, to_date)
        |> Ash.aggregate(result_aggregates(), actor: current_user, tenant: tenant_id)

      result_counts = Map.new(result_counts, fn {name, n} -> {to_string(name), n || 0} end)
      total_count = result_counts[filters["result"]] || result_counts["all"]
      total_pages = max(1, ceil(total_count / per_page))

      # The page can come from the URL, so it may point past the end once
      # executions aged out of the window or a link was shared; show the last
      # page rather than none.
      page = page |> max(1) |> min(total_pages)
      offset = (page - 1) * per_page

      {:ok, executions} =
        query
        |> Ash.Query.offset(offset)
        |> Ash.Query.limit(per_page)
        |> Ash.read(actor: current_user, tenant: tenant_id)

      # Prune the expanded rows to this page and republish them, then load the
      # detail those rows render. Both must happen BEFORE the stream reset
      # below: a stream_insert after a reset appends, which would drop every
      # expanded row to the bottom of the list.
      socket = sync_expanded_rows(socket, executions)
      executions = load_details_for_expanded(socket, executions)

      socket
      |> assign(:current_page, page)
      |> assign(:total_count, total_count)
      |> put_result_counts(result_counts)
      |> assign(:displayed_count, length(executions))
      |> assign(:total_pages, total_pages)
      |> stream(:executions, executions, reset: true)
    rescue
      e ->
        Logger.error("Failed to load executions: #{inspect(e)}")
        socket
    end
  end

  defp result_aggregates do
    [
      Aggregate.new!(TestExecution, :all, :count, [])
      | for result <- [:success, :failure, :error, :timeout] do
          Aggregate.new!(TestExecution, result, :count,
            query: [filter: Ash.Expr.expr(execution_result == ^result)]
          )
        end
    ]
  end

  defp put_result_counts(socket, counts) do
    if counts != socket.assigns.result_counts,
      do: send(self(), {:executions_tab, {:result_counts, counts}})

    assign(socket, :result_counts, counts)
  end

  # Keeps `expanded_rows` to the ids actually on the page and publishes the
  # pruned set, so the URL mirrors the visible table instead of accumulating
  # ids from earlier pages and filters.
  defp sync_expanded_rows(socket, executions) do
    loaded = MapSet.new(executions, &to_string(&1.id))
    expanded = ExpansionIds.resolve(socket.assigns.expanded_rows, loaded)

    notify_row_expansion(expanded)

    assign(socket, :expanded_rows, expanded)
  end

  # Swaps fully loaded executions in for the expanded rows before the stream
  # reset - the list query skips the :test association and the enriched
  # assertion results the expanded panel renders.
  defp load_details_for_expanded(socket, executions) do
    expanded = socket.assigns.expanded_rows

    if MapSet.size(expanded) == 0 do
      executions
    else
      Enum.map(executions, fn execution ->
        if MapSet.member?(expanded, to_string(execution.id)) do
          case load_execution_details(socket, execution.id) do
            {:ok, loaded} ->
              loaded

            {:error, error} ->
              Logger.warning(
                "[ExecutionsTab] Failed to load expanded execution #{execution.id}: #{inspect(error)}"
              )

              execution
          end
        else
          execution
        end
      end)
    end
  end

  # The row detail an expanded execution renders: the :test relationship plus
  # enriched assertion results (what the old details modal loaded on demand).
  defp toggle_expand(socket, id) do
    expanded_rows = socket.assigns.expanded_rows

    expanded_rows =
      if MapSet.member?(expanded_rows, id) do
        MapSet.delete(expanded_rows, id)
      else
        MapSet.put(expanded_rows, id)
      end

    socket = assign(socket, :expanded_rows, expanded_rows)

    # Mirror the expansion in the URL so it survives tab switches and reloads
    notify_row_expansion(expanded_rows)

    # Stream rows don't re-render when assigns change, so re-insert the row on
    # BOTH expand and collapse - otherwise the expanded panel never shows/hides.
    # The refetch also loads the :test relationship and enriches assertion
    # results (the data the old details modal loaded on demand).
    socket =
      case load_execution_details(socket, id) do
        {:ok, execution} ->
          stream_insert(socket, :executions, execution)

        {:error, error} ->
          Logger.error(
            "[ExecutionsTab] Failed to load execution #{id} for row expansion: #{inspect(error)}"
          )

          notify_error(socket, "Failed to load execution details")
      end

    {:noreply, socket}
  end

  defp load_execution_details(socket, execution_id) do
    case Ash.get(TestExecution, execution_id,
           load: [:test_name, :test_type, :test],
           actor: socket.assigns.current_user,
           tenant: socket.assigns.tenant_id
         ) do
      {:ok, execution} -> {:ok, enrich_assertion_results(execution)}
      {:error, error} -> {:error, error}
    end
  end

  defp apply_execution_filters(query, filters) do
    query
    |> filter_by_result(filters["result"])
    |> filter_by_execution_type(filters["type"])
    |> filter_by_test_name(filters["test_name"])
  end

  defp filter_by_result(query, result)
       when result in ["success", "failure", "error", "timeout"] do
    Ash.Query.filter(query, execution_result == ^String.to_existing_atom(result))
  end

  defp filter_by_result(query, _), do: query

  defp filter_by_execution_type(query, type) when type in ["mock", "spy", "probe"] do
    Ash.Query.filter(query, execution_type == ^String.to_existing_atom(type))
  end

  defp filter_by_execution_type(query, _), do: query

  # Case-insensitive, like the live predicate: `test.name` is a plain string,
  # so a binary here would compile to a case-sensitive LIKE. A CiString makes
  # it ILIKE, and `contains` escapes `%` and `_` so they match literally, as
  # `String.contains?/2` does.
  defp filter_by_test_name(query, name) when is_binary(name) and name != "" do
    Ash.Query.filter(query, contains(test.name, ^Ash.CiString.new(name)))
  end

  defp filter_by_test_name(query, _), do: query

  defp filter_by_time_range(query, nil, _to_date), do: query
  defp filter_by_time_range(query, _from_date, nil), do: query

  defp filter_by_time_range(query, from_date, to_date) do
    alias Alternera.Partition.UUIDv7
    from_id = UUIDv7.from_datetime(from_date)
    to_id = UUIDv7.upper_bound(to_date)
    Ash.Query.filter(query, id >= ^from_id and id <= ^to_id)
  end

  # While paused `now` is the pause anchor, pinning both ends of the window so a
  # reload of the frozen view returns the same executions.
  defp calculate_date_range(socket, timezone) do
    %{time_range: range, date_from: from, date_to: to, time_anchor: anchor} = socket.assigns
    DatetimeHelpers.window(range, from, to, timezone, socket.assigns[:paused_at], 60, anchor)
  end

  # Event handlers

  @impl true
  def handle_event("filter_change", params, socket) do
    filters = %{
      "result" => params["result"] || "all",
      "type" => params["type"] || "all",
      "test_name" => params["test_name"] || ""
    }

    {:noreply, put_filters(socket, filters)}
  end

  def handle_event("clear_filters", _params, socket) do
    filters = %{"result" => "all", "type" => "all", "test_name" => ""}

    {:noreply, put_filters(socket, filters)}
  end

  def handle_event("change_time_range", %{"time_range" => "custom"}, socket) do
    {date_from, date_to} =
      FilterHelpers.default_custom_date_range(
        socket.assigns.date_from,
        socket.assigns.date_to,
        socket.assigns.timezone
      )

    filter_errors =
      FilterHelpers.validate_date_range_fields(socket.assigns.filter_errors, date_from, date_to)

    socket =
      socket
      |> assign(:time_range, :custom)
      |> assign(:time_anchor, nil)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)
      |> assign(:current_page, 1)
      |> notify_url_params_change()

    socket = if map_size(filter_errors) == 0, do: load_executions(socket), else: socket

    {:noreply, socket}
  end

  # The option naming an earlier window ‹ › stepped to: the range is kept.
  def handle_event("change_time_range", %{"time_range" => ""}, socket), do: {:noreply, socket}

  def handle_event("change_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = DatetimeHelpers.parse_time_range(time_range_str, 60)

    socket =
      socket
      |> assign(:time_range, time_range)
      |> assign(:time_anchor, nil)
      |> assign(:filter_errors, %{})
      |> assign(:current_page, 1)
      |> load_executions()
      |> notify_url_params_change()

    {:noreply, socket}
  end

  # The time range's ‹ ›: the window before or after — see `Periods`. A
  # period or rolling range keeps its range and moves its anchor; a custom one
  # moves its dates.
  def handle_event("step_range", %{"dir" => dir}, socket) do
    %{time_range: range, time_anchor: anchor, date_from: from, date_to: to, timezone: tz} =
      socket.assigns

    stepped =
      case Periods.step_target(range, anchor, from, to, tz, dir) do
        {:anchor, anchor} -> assign(socket, :time_anchor, anchor)
        {:dates, date_from, date_to} -> assign(socket, date_from: date_from, date_to: date_to)
        nil -> nil
      end

    if stepped do
      {:noreply,
       stepped
       |> assign(:current_page, 1)
       |> load_executions()
       |> notify_url_params_change()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("change_date_range", %{"date_from" => date_from}, socket) do
    handle_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_date_range", %{"date_to" => date_to}, socket) do
    handle_date_range_change(socket, socket.assigns.date_from, date_to)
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
        |> load_executions()
      end

    # Notify parent to update StreamBuffer pause state
    send(self(), {:test_executions_pause_changed, new_paused})

    {:noreply, socket}
  end

  # Server-side row expansion (alternera_expandable_table). A
  # click on a collapsed row opens the execution as a Workbench tab
  # instead of expanding it in place (the Workbench reads it and logs
  # one that does not open); a row the URL expanded still collapses.
  def handle_event("toggle_expand", %{"id" => id}, socket) do
    if MapSet.member?(socket.assigns.expanded_rows, id),
      do: toggle_expand(socket, id),
      else: {:noreply, Workbench.open_or_queue(socket, "test-execution:" <> id)}
  end

  def handle_event(
        "enable_normalize_json",
        %{"assertion-id" => assertion_id, "execution-id" => execution_id},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    case load_test_for_execution(execution_id, socket) do
      {:ok, test} ->
        updated_assertions =
          enable_normalize_json_on_assertion(test.assertions, assertion_id)

        if updated_assertions == test.assertions do
          {:noreply, notify_error(socket, "Assertion not found in test")}
        else
          case Test.update(test, %{assertions: updated_assertions},
                 tenant: tenant_id,
                 actor: current_user
               ) do
            {:ok, _updated_test} ->
              {:noreply, notify_success(socket, "JSON normalization enabled on assertion")}

            {:error, error} ->
              Logger.error("[ExecutionsTab] Failed to enable normalize_json: #{inspect(error)}")
              {:noreply, notify_error(socket, "Failed to update assertion")}
          end
        end

      {:error, _reason} ->
        {:noreply, notify_error(socket, "Could not load test")}
    end
  end

  def handle_event(
        "update_assertion",
        %{"assertion-id" => assertion_id, "execution-id" => execution_id, "actual" => actual},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    case load_execution_with_test(execution_id, socket) do
      {:ok, %{test: test} = execution} ->
        # The observed value is read from the execution, not from the page:
        # the page is sent it masked, and what is accepted is what was seen.
        observed =
          execution
          |> enrich_assertion_results()
          |> TestDisplayMasking.observed_actual(assertion_id, actual)

        # Update the assertion's value in the test's assertions structure
        updated_assertions =
          update_assertion_value(test.assertions, assertion_id, parse_actual_value(observed))

        cond do
          TestDisplayMasking.redacted_actual?(observed) ->
            Logger.warning(
              "[ExecutionsTab] Cannot update assertion #{inspect(assertion_id)}: " <>
                "the observed value was redacted"
            )

            {:noreply,
             notify_error(
               socket,
               "The observed value was redacted before it was stored. Edit the assertion by hand."
             )}

          updated_assertions == test.assertions ->
            {:noreply, notify_error(socket, "Assertion not found in test")}

          true ->
            case Test.update(test, %{assertions: updated_assertions},
                   tenant: tenant_id,
                   actor: current_user
                 ) do
              {:ok, _updated_test} ->
                {:noreply, notify_success(socket, "Assertion updated to match actual value")}

              {:error, error} ->
                Logger.error("[ExecutionsTab] Failed to update assertion: #{inspect(error)}")
                {:noreply, notify_error(socket, "Failed to update assertion")}
            end
        end

      {:error, _reason} ->
        {:noreply, notify_error(socket, "Could not load test")}
    end
  end

  def handle_event("go_to_page", %{"page" => page}, socket) do
    page = String.to_integer(page)

    socket =
      socket
      |> assign(:current_page, page)
      |> load_executions()
      |> notify_url_params_change()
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
    {:noreply, load_executions(socket)}
  end

  # Helper functions

  defp put_filters(socket, filters) do
    socket
    |> assign(:filters, filters)
    |> assign(:active_filter_count, count_active_filters(filters))
    |> assign(:current_page, 1)
    |> load_executions()
    |> notify_url_params_change()
  end

  # Batched real-time execution handling (StreamBuffer, forwarded by parent)

  defp process_execution_batch(socket, batch) do
    tenant_id = socket.assigns.tenant_id

    # The list bounds its window on the UUIDv7 primary key, so a live execution
    # is held to the same bounds. Worked out once per batch and never kept in
    # an assign: a relative range slides, so a stored copy would go stale.
    bounds = DatetimeHelpers.id_bounds(calculate_date_range(socket, socket.assigns.timezone))

    # Process each message in the batch
    Enum.reduce(batch.messages, socket, fn message, acc_socket ->
      case message do
        {:test_execution, execution} ->
          # Verify tenant isolation (tenant_id may arrive as a 16-byte binary UUID)
          execution_tenant_id = StreamTypes.normalize_tenant_id(execution.tenant_id)
          current_tenant_id = StreamTypes.normalize_tenant_id(tenant_id)

          if not is_nil(current_tenant_id) and execution_tenant_id == current_tenant_id do
            case load_execution_for_stream(execution.id, acc_socket) do
              {:ok, loaded_execution} ->
                handle_live_execution(acc_socket, loaded_execution, bounds)

              {:error, _reason} ->
                acc_socket
            end
          else
            acc_socket
          end

        _ ->
          acc_socket
      end
    end)
  end

  # Refetch the record so the :test_name/:test_type display calculations are
  # loaded (the broadcast payload is a plain map without them). The DB row is
  # written by a batched buffer, so a rare not-yet-visible race is possible -
  # log and skip the message; the row still appears on the next manual refresh.
  defp load_execution_for_stream(execution_id, socket) do
    case Ash.get(TestExecution, execution_id,
           load: [:test_name, :test_type],
           actor: socket.assigns.current_user,
           tenant: socket.assigns.tenant_id
         ) do
      {:ok, execution} ->
        {:ok, execution}

      {:error, error} ->
        Logger.warning(
          "[ExecutionsTab] Failed to load live test execution #{execution_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp handle_live_execution(socket, execution, bounds) do
    socket = count_live_result(socket, execution, bounds)

    cond do
      socket.assigns.paused ->
        assign(socket, :pending_updates, socket.assigns.pending_updates + 1)

      socket.assigns.current_page == 1 ->
        # Check if the execution passes current filters before inserting
        if execution_passes_filters?(execution, socket.assigns.filters, bounds) do
          socket
          |> stream_insert(:executions, execution, at: 0, limit: @page_size)
          |> increment_execution_counts()
        else
          socket
        end

      true ->
        # Not on page 1 - just increment the new executions counter
        assign(socket, :new_executions_count, socket.assigns.new_executions_count + 1)
    end
  end

  # One more of its result, when the other filters let it through.
  defp count_live_result(%{assigns: %{paused: true}} = socket, _execution, _bounds), do: socket

  defp count_live_result(socket, execution, bounds) do
    filters = Map.put(socket.assigns.filters, "result", "all")

    if execution_passes_filters?(execution, filters, bounds) do
      add = &Map.update(&2, &1, 1, fn n -> n + 1 end)
      result = to_string(execution.execution_result)
      put_result_counts(socket, add.(result, add.("all", socket.assigns.result_counts)))
    else
      socket
    end
  end

  defp increment_execution_counts(socket) do
    total_count = socket.assigns.total_count + 1

    socket
    |> assign(:total_count, total_count)
    |> assign(:displayed_count, min(socket.assigns.displayed_count + 1, socket.assigns.per_page))
    |> assign(:total_pages, max(1, ceil(total_count / socket.assigns.per_page)))
  end

  # Check if a test execution passes all current filters (for real-time updates).
  # `bounds` is the list's id window; without it a custom range that has
  # already ended still took every new execution.
  defp execution_passes_filters?(execution, filters, bounds) do
    DatetimeHelpers.within_id_bounds?(execution.id, bounds) and
      result_filter_match?(execution, filters["result"]) and
      type_filter_match?(execution, filters["type"]) and
      test_name_filter_match?(execution, filters["test_name"])
  end

  defp result_filter_match?(_execution, result) when result in [nil, "", "all"], do: true

  defp result_filter_match?(execution, result),
    do: to_string(execution.execution_result) == result

  defp type_filter_match?(_execution, type) when type in [nil, "", "all"], do: true

  defp type_filter_match?(execution, type), do: to_string(execution.execution_type) == type

  defp test_name_filter_match?(_execution, name) when name in [nil, ""], do: true

  defp test_name_filter_match?(execution, name) do
    value = String.downcase(execution.test_name || "")
    String.contains?(value, String.downcase(name))
  end

  # Load the test behind an execution (for assertion updates from expanded rows)
  defp load_test_for_execution(execution_id, socket) do
    with {:ok, execution} <- load_execution_with_test(execution_id, socket) do
      {:ok, execution.test}
    end
  end

  defp load_execution_with_test(execution_id, socket) do
    case Ash.get(TestExecution, execution_id,
           load: [:test],
           actor: socket.assigns.current_user,
           tenant: socket.assigns.tenant_id
         ) do
      {:ok, %TestExecution{test: nil}} ->
        Logger.error(
          "[ExecutionsTab] Test not loaded for execution #{execution_id} (deleted test?)"
        )

        {:error, :test_not_found}

      {:ok, execution} ->
        {:ok, execution}

      {:error, error} ->
        Logger.error(
          "[ExecutionsTab] Failed to load execution #{execution_id} for assertion update: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp handle_date_range_change(socket, date_from, date_to) do
    filter_errors =
      FilterHelpers.validate_date_range_fields(socket.assigns.filter_errors, date_from, date_to)

    socket =
      socket
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)
      |> assign(:current_page, 1)

    socket =
      if map_size(filter_errors) == 0 do
        socket
        |> load_executions()
        |> notify_url_params_change()
      else
        socket
      end

    {:noreply, socket}
  end

  defp count_active_filters(filters) do
    count = 0
    count = if filters["result"] != "all", do: count + 1, else: count
    count = if filters["type"] != "all", do: count + 1, else: count
    count = if filters["test_name"] != "", do: count + 1, else: count
    count
  end

  # Public helper functions for template

  @doc """
  Which engine matched this execution: `:compiled`, `:interpreted`, or nil
  for rows recorded before the mode was captured.

  Stored inside `matched_conditions` (a plain map attribute, so no migration
  was needed); JSONB round-trips atom keys and values to strings.
  """
  def execution_evaluation_mode(execution) do
    case Map.get(execution, :matched_conditions) do
      %{} = matched ->
        case Map.get(matched, :evaluation_mode) || Map.get(matched, "evaluation_mode") do
          mode when mode in [:compiled, "compiled"] -> :compiled
          mode when mode in [:interpreted, "interpreted"] -> :interpreted
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @doc """
  The compiled test version that served this execution, or nil.

  Recorded per execution because the active version changes over time — an
  old row must keep saying which version actually ran, not whichever is
  active now.
  """
  def execution_compiled_version(execution) do
    case Map.get(execution, :matched_conditions) do
      %{} = matched ->
        value =
          Map.get(matched, :compiled_tests_version) ||
            Map.get(matched, "compiled_tests_version")

        if is_integer(value), do: value

      _ ->
        nil
    end
  end

  def result_badge_class(:success),
    do: "alternera-pill-blue"

  def result_badge_class(:failure),
    do: "alternera-pill-red"

  def result_badge_class(:error),
    do: "alternera-pill-orange"

  def result_badge_class(:timeout),
    do: "alternera-pill-yellow"

  def result_badge_class(_), do: "alternera-pill-gray"

  def type_badge_class(:mock),
    do: "alternera-pill-purple"

  def type_badge_class(:spy),
    do: "alternera-pill-cyan"

  def type_badge_class(:probe),
    do: "alternera-pill-blue"

  def type_badge_class(_), do: "alternera-pill-gray"

  @doc """
  Display name for an execution.

  `test_name` is `expr(test.name)` through the relationship, so it is nil
  whenever the test has been deleted — which a COMPILED module makes routine,
  since it keeps serving a test that is gone from the DB. Falls back to the
  name snapshotted at execution time before giving up.
  """
  def execution_test_name(execution) do
    snapshot =
      case Map.get(execution, :matched_conditions) do
        %{} = matched -> Map.get(matched, :test_name) || Map.get(matched, "test_name")
        _ -> nil
      end

    cond do
      is_binary(Map.get(execution, :test_name)) -> Map.get(execution, :test_name)
      is_binary(snapshot) and snapshot != "" -> snapshot
      true -> "Unknown"
    end
  end

  @doc """
  The mock response delay actually slept, in microseconds, or nil.

  Deliberately NOT part of `execution_total_duration_us/1`: a configured
  delay is waiting the user asked for, not proxy cost, and it used to sit
  inside the recorded execution time where it dwarfed everything else.
  """
  defdelegate execution_response_delay_us(execution),
    to: TestExecutionComponents,
    as: :response_delay_us

  @doc """
  The time a request queued for its mock's concurrency limit, in microseconds,
  or nil. Not part of `execution_total_duration_us/1`, like the response delay.
  """
  defdelegate execution_queue_wait_us(execution),
    to: TestExecutionComponents,
    as: :queue_wait_us

  defdelegate execution_over_limit_text(execution),
    to: TestExecutionComponents,
    as: :over_limit_text

  @doc """
  Total cost of an execution: matching + execution.

  The table shows this rather than the execution slice alone, so the column
  reflects what the request actually paid — matching can dominate (a cold
  compiled-module load, say) and used to be invisible here. The expanded row
  keeps the two apart under Timing.

  nil only when neither part was recorded; a missing half counts as 0, since
  executions written before matching was measured stored 0 anyway.
  """
  defdelegate execution_total_duration_us(execution),
    to: TestExecutionComponents,
    as: :total_duration_us

  def format_result(:success), do: "Success"
  def format_result(:failure), do: "Failure"
  def format_result(:error), do: "Error"
  def format_result(:timeout), do: "Timeout"
  def format_result(result), do: to_string(result)

  def format_type(:mock), do: "Mock"
  def format_type(:spy), do: "Spy"
  def format_type(:probe), do: "Probe"
  def format_type(type), do: to_string(type)

  # Probes are listed only when the tenant has them switched on.
  defp type_options(probes_enabled?) do
    [{"All Types", "all"}, {"Mock", "mock"}, {"Spy", "spy"}] ++
      if probes_enabled?, do: [{"Probe", "probe"}], else: []
  end

  defdelegate format_timestamp(ts, tz), to: FormatHelpers

  # Update assertion value helpers

  defp parse_actual_value(value), do: AssertionHelpers.accepted_assertion_value(value)

  defp update_assertion_value(assertions, assertion_id, new_value),
    do: AssertionHelpers.update_assertion_value(assertions, assertion_id, new_value)

  defp enrich_assertion_results(execution),
    do: AssertionHelpers.enrich_assertion_results(execution)

  defp enable_normalize_json_on_assertion(assertions, assertion_id),
    do: AssertionHelpers.enable_normalize_json_on_assertion(assertions, assertion_id)
end
