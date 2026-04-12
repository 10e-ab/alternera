defmodule ReactiveProxyWeb.Tests.ExecutionsTab do
  @moduledoc """
  LiveComponent for viewing test execution history.
  Shows all test executions (mocks, spies, probes) with filtering and details.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query
  import ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution
  alias ReactiveProxyWeb.ProxyMonitor.FilterHelpers
  alias ReactiveProxyWeb.ProxyMonitor.Shared.{DatetimeHelpers, FormatHelpers}
  alias ReactiveProxyWeb.Tests.AssertionHelpers

  @page_size 50

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:total_count, 0)
     |> assign(:displayed_count, 0)
     |> assign(:current_page, 1)
     |> assign(:per_page, @page_size)
     |> assign(:total_pages, 0)
     |> assign(:selected_execution, nil)
     |> assign(:filters, %{
       "result" => "all",
       "type" => "all",
       "test_name" => ""
     })
     |> assign(
       :filter_form,
       to_form(%{
         "result" => "all",
         "type" => "all",
         "test_name" => ""
       })
     )
     |> assign(:filters_collapsed, false)
     |> assign(:active_filter_count, 0)
     |> assign(:filter_errors, %{})
     |> assign(:time_range, 60)
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     |> stream(:executions, [], reset: true)}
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
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)

    socket = if map_size(filter_errors) == 0, do: load_executions(socket), else: socket
    {:ok, socket}
  end

  def update(%{set_time_range: time_range}, socket) do
    socket =
      socket
      |> assign(:time_range, time_range)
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
          |> apply_url_params(assigns[:url_params] || %{})
          |> subscribe_to_updates()

        if map_size(socket.assigns.filter_errors) == 0 do
          load_executions(socket)
        else
          socket
        end
      end

    {:ok, socket}
  end

  # Apply URL params to socket assigns on init
  defp apply_url_params(socket, params) do
    # Read filters from URL params (using tests_ prefix for consistency)
    filters = %{
      "result" => params["tests_result"] || "all",
      "type" => params["tests_type"] || "all",
      "test_name" => params["tests_exec_name"] || ""
    }

    time_range = parse_time_range(params["time_range"])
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
    |> assign(:filter_form, to_form(filters))
    |> assign(:active_filter_count, count_active_filters(filters))
    |> assign(:time_range, time_range)
    |> assign(:date_from, date_from)
    |> assign(:date_to, date_to)
    |> assign(:filter_errors, filter_errors)
    |> assign(:filters_collapsed, params["tests_filters_collapsed"] == "true")
  end

  defp parse_time_range(nil), do: 60
  defp parse_time_range("custom"), do: :custom

  defp parse_time_range(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> 60
    end
  end

  defp parse_time_range(_), do: 60

  # Notify parent to update URL params
  defp notify_url_params_change(socket) do
    params = build_url_params(socket)
    send(self(), {:executions_tab, {:update_url_params, params}})
    socket
  end

  defp build_url_params(socket) do
    filters = socket.assigns.filters
    time_range = socket.assigns.time_range

    %{}
    |> maybe_put_param("tests_result", filters["result"], "all")
    |> maybe_put_param("tests_type", filters["type"], "all")
    |> maybe_put_param("tests_exec_name", filters["test_name"], "")
    |> maybe_put_param("time_range", format_time_range(time_range), "60")
    |> maybe_put_param("date_from", socket.assigns.date_from, "")
    |> maybe_put_param("date_to", socket.assigns.date_to, "")
  end

  defp format_time_range(:custom), do: "custom"
  defp format_time_range(val) when is_integer(val), do: to_string(val)
  defp format_time_range(_), do: "60"

  defp maybe_put_param(params, _key, value, default)
       when value == default or value == "" or is_nil(value) do
    params
  end

  defp maybe_put_param(params, key, value, _default), do: Map.put(params, key, value)

  defp subscribe_to_updates(socket) do
    tenant_id = socket.assigns.tenant_id

    if Phoenix.LiveView.connected?(socket) do
      Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "tenant:#{tenant_id}:test_executions")
    end

    socket
  end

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

      # Get total count and paginated results
      {:ok, total_count} = Ash.count(query, actor: current_user, tenant: tenant_id)
      total_pages = max(1, ceil(total_count / per_page))
      offset = (page - 1) * per_page

      {:ok, executions} =
        query
        |> Ash.Query.offset(offset)
        |> Ash.Query.limit(per_page)
        |> Ash.read(actor: current_user, tenant: tenant_id)

      socket
      |> assign(:total_count, total_count)
      |> assign(:displayed_count, length(executions))
      |> assign(:total_pages, total_pages)
      |> stream(:executions, executions, reset: true)
    rescue
      e ->
        Logger.error("Failed to load executions: #{inspect(e)}")
        socket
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

  defp filter_by_test_name(query, name) when is_binary(name) and name != "" do
    Ash.Query.filter(query, contains(test.name, ^name))
  end

  defp filter_by_test_name(query, _), do: query

  defp filter_by_time_range(query, nil, _to_date), do: query
  defp filter_by_time_range(query, _from_date, nil), do: query

  defp filter_by_time_range(query, from_date, to_date) do
    alias ReactiveProxy.Partition.UUIDv7
    from_id = UUIDv7.from_datetime(from_date)
    to_id = UUIDv7.upper_bound(to_date)
    Ash.Query.filter(query, id >= ^from_id and id <= ^to_id)
  end

  defp calculate_date_range(socket, timezone) do
    case socket.assigns.time_range do
      :custom ->
        from = DatetimeHelpers.parse_datetime(socket.assigns.date_from, timezone)
        to = DatetimeHelpers.parse_datetime(socket.assigns.date_to, timezone)
        {from, to}

      minutes when is_integer(minutes) ->
        now = DateTime.utc_now()
        from_date = DateTime.add(now, -minutes, :minute)
        {from_date, now}

      _ ->
        now = DateTime.utc_now()
        from_date = DateTime.add(now, -60, :minute)
        {from_date, now}
    end
  end

  # Event handlers

  @impl true
  def handle_event("filter_change", %{"_target" => _target} = params, socket) do
    filters = %{
      "result" => params["result"] || "all",
      "type" => params["type"] || "all",
      "test_name" => params["test_name"] || ""
    }

    active_count = count_active_filters(filters)

    socket =
      socket
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:active_filter_count, active_count)
      |> assign(:current_page, 1)
      |> load_executions()
      |> notify_url_params_change()

    {:noreply, socket}
  end

  def handle_event("clear_filters", _params, socket) do
    filters = %{"result" => "all", "type" => "all", "test_name" => ""}

    socket =
      socket
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:active_filter_count, 0)
      |> assign(:current_page, 1)
      |> load_executions()
      |> notify_url_params_change()

    {:noreply, socket}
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
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)
      |> notify_url_params_change()

    socket = if map_size(filter_errors) == 0, do: load_executions(socket), else: socket

    {:noreply, socket}
  end

  def handle_event("change_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = SafeParams.to_time_range(time_range_str)

    socket =
      socket
      |> assign(:time_range, time_range)
      |> assign(:filter_errors, %{})
      |> assign(:current_page, 1)
      |> load_executions()
      |> notify_url_params_change()

    {:noreply, socket}
  end

  def handle_event("change_date_range", %{"date_from" => date_from}, socket) do
    handle_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_date_range", %{"date_to" => date_to}, socket) do
    handle_date_range_change(socket, socket.assigns.date_from, date_to)
  end

  def handle_event("toggle_filters", _params, socket) do
    {:noreply, assign(socket, :filters_collapsed, !socket.assigns.filters_collapsed)}
  end

  def handle_event("show_details", %{"id" => id}, socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    case Ash.get(TestExecution, id,
           load: [:test_name, :test_type, :test],
           actor: current_user,
           tenant: tenant_id
         ) do
      {:ok, execution} ->
        execution = enrich_assertion_results(execution)
        {:noreply, assign(socket, :selected_execution, execution)}

      {:error, error} ->
        Logger.error("Failed to load execution #{id}: #{inspect(error)}")
        {:noreply, socket}
    end
  end

  def handle_event("close_modal", _params, socket) do
    {:noreply, assign(socket, :selected_execution, nil)}
  end

  def handle_event("enable_normalize_json", %{"assertion-id" => assertion_id}, socket) do
    execution = socket.assigns.selected_execution
    test = execution.test
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    if is_nil(test) do
      Logger.error("[ExecutionsTab] Cannot enable normalize_json: test not loaded")
      {:noreply, notify_error(socket, "Could not load test")}
    else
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
    end
  end

  def handle_event(
        "update_assertion",
        %{"assertion-id" => assertion_id, "actual" => actual},
        socket
      ) do
    execution = socket.assigns.selected_execution
    test = execution.test
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    if is_nil(test) do
      Logger.error("[ExecutionsTab] Cannot update assertion: test not loaded")
      {:noreply, notify_error(socket, "Could not load test")}
    else
      # Parse actual value (it may be a JSON string)
      parsed_actual = parse_actual_value(actual)

      # Update the assertion's value in the test's assertions structure
      updated_assertions = update_assertion_value(test.assertions, assertion_id, parsed_actual)

      if updated_assertions == test.assertions do
        {:noreply, notify_error(socket, "Assertion not found in test")}
      else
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
    end
  end

  def handle_event("go_to_page", %{"page" => page}, socket) do
    page = String.to_integer(page)

    socket =
      socket
      |> assign(:current_page, page)
      |> load_executions()

    {:noreply, socket}
  end

  def handle_event("refresh", _params, socket) do
    {:noreply, load_executions(socket)}
  end

  # Handle PubSub updates
  def handle_info({:new_test_execution, _execution}, socket) do
    # Reload to get latest executions
    {:noreply, load_executions(socket)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # Helper functions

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

  def result_badge_class(:success),
    do: "bg-blue-100 text-blue-800 dark:bg-blue-900/30 dark:text-blue-400"

  def result_badge_class(:failure),
    do: "bg-red-100 text-red-800 dark:bg-red-900/30 dark:text-red-400"

  def result_badge_class(:error),
    do: "bg-orange-100 text-orange-800 dark:bg-orange-900/30 dark:text-orange-400"

  def result_badge_class(:timeout),
    do: "bg-yellow-100 text-yellow-800 dark:bg-yellow-900/30 dark:text-yellow-400"

  def result_badge_class(_), do: "bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-400"

  def type_badge_class(:mock),
    do: "bg-purple-100 text-purple-800 dark:bg-purple-900/30 dark:text-purple-400"

  def type_badge_class(:spy),
    do: "bg-cyan-100 text-cyan-800 dark:bg-cyan-900/30 dark:text-cyan-400"

  def type_badge_class(:probe),
    do: "bg-blue-100 text-blue-800 dark:bg-blue-900/30 dark:text-blue-400"

  def type_badge_class(_), do: "bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-400"

  def format_duration(nil), do: "-"
  def format_duration(us) when us < 1000, do: "#{us}µs"
  def format_duration(us) when us < 1_000_000, do: "#{Float.round(us / 1000, 1)}ms"
  def format_duration(us), do: "#{Float.round(us / 1_000_000, 2)}s"

  def format_result(:success), do: "Success"
  def format_result(:failure), do: "Failure"
  def format_result(:error), do: "Error"
  def format_result(:timeout), do: "Timeout"
  def format_result(result), do: to_string(result)

  def format_type(:mock), do: "Mock"
  def format_type(:spy), do: "Spy"
  def format_type(:probe), do: "Probe"
  def format_type(type), do: to_string(type)

  defdelegate format_timestamp(ts, tz), to: FormatHelpers
  defdelegate get_timezone_abbreviation(tz), to: FormatHelpers

  # Update assertion value helpers

  defp parse_actual_value(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, parsed} -> parsed
      {:error, _} -> value
    end
  end

  defp parse_actual_value(value), do: value

  defp update_assertion_value(assertions, assertion_id, new_value),
    do: AssertionHelpers.update_assertion_value(assertions, assertion_id, new_value)

  defp enrich_assertion_results(execution),
    do: AssertionHelpers.enrich_assertion_results(execution)

  defp enable_normalize_json_on_assertion(assertions, assertion_id),
    do: AssertionHelpers.enable_normalize_json_on_assertion(assertions, assertion_id)
end
