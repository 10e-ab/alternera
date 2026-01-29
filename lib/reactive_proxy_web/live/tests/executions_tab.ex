defmodule ReactiveProxyWeb.Tests.ExecutionsTab do
  @moduledoc """
  LiveComponent for viewing test execution history.
  Shows all test executions (mocks, spies, probes) with filtering and details.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query
  alias ReactiveProxy.Testing.TestExecution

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
     |> stream(:executions, [], reset: true)}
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

    socket =
      if socket.assigns.initialized do
        socket
      else
        socket
        |> assign(:initialized, true)
        |> subscribe_to_updates()
        |> load_executions()
      end

    {:ok, socket}
  end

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

    try do
      # Only load calculations needed for display, not full :test association
      # This significantly reduces memory usage per execution
      query =
        TestExecution
        |> Ash.Query.load([:test_name, :test_type])
        |> Ash.Query.sort(inserted_at: :desc)
        |> apply_execution_filters(filters)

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

    {:noreply, socket}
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
        {:noreply, assign(socket, :selected_execution, execution)}

      {:error, error} ->
        Logger.error("Failed to load execution #{id}: #{inspect(error)}")
        {:noreply, socket}
    end
  end

  def handle_event("close_modal", _params, socket) do
    {:noreply, assign(socket, :selected_execution, nil)}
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

  defp count_active_filters(filters) do
    count = 0
    count = if filters["result"] != "all", do: count + 1, else: count
    count = if filters["type"] != "all", do: count + 1, else: count
    count = if filters["test_name"] != "", do: count + 1, else: count
    count
  end

  # Public helper functions for template

  def result_badge_class(:success),
    do: "bg-green-100 text-green-800 dark:bg-green-900/30 dark:text-green-400"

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
  def format_duration(ms) when ms < 1000, do: "#{ms}ms"
  def format_duration(ms), do: "#{Float.round(ms / 1000, 2)}s"

  def format_result(:success), do: "Success"
  def format_result(:failure), do: "Failure"
  def format_result(:error), do: "Error"
  def format_result(:timeout), do: "Timeout"
  def format_result(result), do: to_string(result)

  def format_type(:mock), do: "Mock"
  def format_type(:spy), do: "Spy"
  def format_type(:probe), do: "Probe"
  def format_type(type), do: to_string(type)
end
