defmodule ReactiveProxyWeb.ScenariosLive do
  @moduledoc """
  LiveView for managing test scenarios.
  """

  use ReactiveProxyWeb, :live_view
  require Logger
  require Ash.Query
  import ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxy.Testing.{Scenario, ScenarioExecution, ScenarioExecutor}

  @page_size 20

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    Logger.info("[Scenarios] Mounting ScenariosLive")

    # Get tenant from current user
    current_user = socket.assigns[:current_user]
    tenant_id = current_user.current_tenant_id

    # Subscribe to scenario updates if connected
    if connected?(socket) do
      Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "tenant:#{tenant_id}:scenarios")
    end

    socket =
      socket
      |> assign(:page_title, "Scenarios")
      |> assign(:current_scope, current_user)
      |> assign(:current_user, current_user)
      |> assign(:tenant_id, tenant_id)
      |> assign(:total_count, 0)
      |> assign(:displayed_count, 0)
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:scenario_executions, %{})
      |> assign(:current_page, 1)
      |> assign(:per_page, @page_size)
      |> assign(:total_pages, 0)
      |> assign(:show_editor, false)
      |> assign(:selected_scenario, nil)
      |> assign(:timezone, "UTC")
      |> assign(:filter_enabled, "all")
      |> assign(:filter_scheduled, "all")
      |> assign(:search_term, "")
      |> stream(:scenarios, [], reset: true)
      |> load_scenarios()

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :edit, %{"id" => id}) do
    case Ash.get(Scenario, id,
           actor: socket.assigns.current_user,
           tenant: socket.assigns.tenant_id
         ) do
      {:ok, scenario} ->
        socket
        |> assign(:page_title, "Edit Scenario")
        |> assign(:selected_scenario, scenario)
        |> assign(:show_editor, true)

      {:error, _} ->
        socket
        |> put_flash(:error, "Scenario not found")
        |> push_navigate(to: ~p"/scenarios")
    end
  end

  defp apply_action(socket, :new, _params) do
    socket
    |> assign(:page_title, "New Scenario")
    |> assign(:selected_scenario, %{
      name: "",
      description: "",
      failure_mode: :stop_on_first_failure,
      steps: [],
      enabled: true,
      cron_schedule: nil,
      schedule_enabled: false,
      webhook_enabled: false
    })
    |> assign(:show_editor, true)
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:page_title, "Scenarios")
    |> assign(:selected_scenario, nil)
    |> assign(:show_editor, false)
  end

  @impl true
  def handle_event("select_tab", %{"tab" => "scenarios"}, socket) do
    # Already on scenarios, do nothing
    {:noreply, socket}
  end

  def handle_event("select_tab", %{"tab" => tab_id}, socket) do
    # Navigate to tests page with the selected tab
    {:noreply, push_navigate(socket, to: ~p"/tests?tests_tab=#{tab_id}")}
  end

  def handle_event("run_scenario", %{"scenario-id" => scenario_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    liveview_pid = self()

    socket = notify_info(socket, "Running scenario...")

    # Run in a Task to avoid blocking the LiveView
    Task.start(fn ->
      case Ash.get(Scenario, scenario_id, actor: current_user, tenant: tenant_id) do
        {:ok, scenario} ->
          case ScenarioExecutor.execute(scenario, tenant_id,
                 triggered_by: :manual,
                 actor: current_user
               ) do
            {:ok, execution} ->
              send(liveview_pid, {:scenario_complete, scenario_id, execution})

            {:error, error} ->
              send(liveview_pid, {:scenario_error, scenario_id, error})
          end

        {:error, _} ->
          send(liveview_pid, {:scenario_error, scenario_id, :not_found})
      end
    end)

    {:noreply, socket}
  end

  def handle_event("toggle_enabled", %{"scenario-id" => scenario_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      fresh_scenario = Ash.get!(Scenario, scenario_id, actor: current_user, tenant: tenant_id)
      new_enabled = !fresh_scenario.enabled

      result =
        fresh_scenario
        |> Ash.Changeset.for_update(:update, %{enabled: new_enabled}, actor: current_user)
        |> Ash.update(tenant: tenant_id)

      case result do
        {:ok, updated_scenario} ->
          socket =
            socket
            |> notify_success(
              "Scenario #{if(updated_scenario.enabled, do: "enabled", else: "disabled")}"
            )
            |> load_scenarios()

          {:noreply, socket}

        {:error, changeset} ->
          Logger.error("Failed to toggle scenario: #{inspect(changeset)}")
          socket = notify_error(socket, "Failed to toggle scenario")
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Scenario not found with ID: #{scenario_id}")
        socket = notify_error(socket, "Scenario not found")
        {:noreply, socket}

      e ->
        Logger.error("Exception in toggle_enabled: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while toggling the scenario")
        {:noreply, socket}
    end
  end

  def handle_event("delete_scenario", %{"scenario-id" => scenario_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      scenario = Ash.get!(Scenario, scenario_id, actor: current_user, tenant: tenant_id)
      result = Ash.destroy(scenario, actor: current_user, tenant: tenant_id)

      case result do
        :ok ->
          socket =
            socket
            |> notify_success("Scenario deleted")
            |> load_scenarios()

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete scenario: #{inspect(error)}")
          socket = notify_error(socket, "Failed to delete scenario")
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Scenario not found with ID: #{scenario_id}")
        socket = notify_error(socket, "Scenario not found")
        {:noreply, socket}

      e ->
        Logger.error("Exception in delete_scenario: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while deleting the scenario")
        {:noreply, socket}
    end
  end

  def handle_event("toggle_expand", %{"scenario-id" => scenario_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    scenario_executions = socket.assigns.scenario_executions

    is_expanding = not MapSet.member?(expanded_rows, scenario_id)

    updated_expanded =
      if is_expanding do
        MapSet.put(expanded_rows, scenario_id)
      else
        MapSet.delete(expanded_rows, scenario_id)
      end

    socket = assign(socket, :expanded_rows, updated_expanded)

    # Load executions when expanding (if not already loaded)
    socket =
      if is_expanding and not Map.has_key?(scenario_executions, scenario_id) do
        load_scenario_executions(socket, scenario_id)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_event("filter_enabled", %{"value" => value}, socket) do
    socket =
      socket
      |> assign(:filter_enabled, value)
      |> assign(:current_page, 1)
      |> load_scenarios()

    {:noreply, socket}
  end

  def handle_event("filter_scheduled", %{"value" => value}, socket) do
    socket =
      socket
      |> assign(:filter_scheduled, value)
      |> assign(:current_page, 1)
      |> load_scenarios()

    {:noreply, socket}
  end

  def handle_event("search", %{"search" => search_term}, socket) do
    socket =
      socket
      |> assign(:search_term, search_term)
      |> assign(:current_page, 1)
      |> load_scenarios()

    {:noreply, socket}
  end

  def handle_event("close_editor", _, socket) do
    socket =
      socket
      |> assign(:show_editor, false)
      |> assign(:selected_scenario, nil)
      |> push_navigate(to: ~p"/scenarios")

    {:noreply, socket}
  end

  def handle_event("save_scenario", %{"scenario" => scenario_params}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    selected_scenario = socket.assigns.selected_scenario

    # Prepare scenario params
    scenario_params = prepare_scenario_params(scenario_params)

    result =
      if selected_scenario && Map.has_key?(selected_scenario, :id) do
        # Update existing scenario
        Ash.update(
          selected_scenario,
          scenario_params,
          actor: current_user,
          tenant: tenant_id
        )
      else
        # Create new scenario
        Ash.create(
          Scenario,
          Map.put(scenario_params, :tenant_id, tenant_id),
          actor: current_user,
          tenant: tenant_id
        )
      end

    case result do
      {:ok, _scenario} ->
        socket =
          socket
          |> notify_success(
            if(selected_scenario && Map.has_key?(selected_scenario, :id),
              do: "Scenario updated",
              else: "Scenario created"
            )
          )
          |> assign(:show_editor, false)
          |> assign(:selected_scenario, nil)
          |> load_scenarios()
          |> push_navigate(to: ~p"/scenarios")

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to save scenario: #{inspect(error)}")
        socket = notify_error(socket, "Failed to save scenario")
        {:noreply, socket}
    end
  end

  def handle_event("regenerate_webhook_token", _, socket) do
    selected_scenario = socket.assigns.selected_scenario

    # Generate new token
    new_token = generate_webhook_token()

    updated_scenario =
      if is_map(selected_scenario) do
        Map.put(selected_scenario, :webhook_token, new_token)
      else
        %{selected_scenario | webhook_token: new_token}
      end

    {:noreply, assign(socket, :selected_scenario, updated_scenario)}
  end

  def handle_event("copy_webhook_url", _, socket) do
    {:noreply, notify_success(socket, "Webhook URL copied to clipboard")}
  end

  # Handle info callbacks
  @impl true
  def handle_info({:scenario_complete, scenario_id, execution}, socket) do
    Logger.info("[Scenarios] Scenario #{scenario_id} completed: #{execution.execution_result}")

    message =
      case execution.execution_result do
        :success -> "Scenario completed successfully!"
        :partial_success -> "Scenario completed with some failures"
        :failure -> "Scenario failed: #{execution.failure_reason || "Unknown error"}"
        _ -> "Scenario completed with result: #{execution.execution_result}"
      end

    socket =
      if execution.execution_result == :success do
        notify_success(socket, message)
      else
        notify_error(socket, message)
      end
      |> load_scenarios()

    {:noreply, socket}
  end

  def handle_info({:scenario_error, scenario_id, error}, socket) do
    Logger.error("[Scenarios] Scenario #{scenario_id} failed to execute: #{inspect(error)}")
    socket = notify_error(socket, "Failed to execute scenario")
    {:noreply, socket}
  end

  # Private functions

  defp load_scenarios(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    page = socket.assigns.current_page
    per_page = socket.assigns.per_page
    filter_enabled = socket.assigns.filter_enabled
    filter_scheduled = socket.assigns.filter_scheduled
    search_term = socket.assigns.search_term
    offset = (page - 1) * per_page

    # Build base query with filters
    base_query =
      Scenario
      |> maybe_filter_by_enabled(filter_enabled)
      |> maybe_filter_by_scheduled(filter_scheduled)
      |> maybe_filter_by_search(search_term)

    # Get total count
    total_count =
      case Ash.count(base_query, actor: current_user, tenant: tenant_id) do
        {:ok, count} -> count
        _ -> 0
      end

    # Apply pagination
    paginated_query =
      base_query
      |> Ash.Query.sort(inserted_at: :desc)
      |> Ash.Query.offset(offset)
      |> Ash.Query.limit(per_page)

    # Fetch paginated results
    scenarios =
      case Ash.read(paginated_query, actor: current_user, tenant: tenant_id) do
        {:ok, results} ->
          results

        {:error, error} ->
          Logger.error("Failed to load scenarios: #{inspect(error)}")
          []
      end

    total_pages = if total_count > 0, do: ceil(total_count / per_page), else: 1

    socket
    |> stream(:scenarios, scenarios, reset: true)
    |> assign(:total_count, total_count)
    |> assign(:displayed_count, length(scenarios))
    |> assign(:total_pages, total_pages)
  end

  defp maybe_filter_by_enabled(query, "all"), do: query
  defp maybe_filter_by_enabled(query, "enabled"), do: Ash.Query.filter(query, enabled == true)
  defp maybe_filter_by_enabled(query, "disabled"), do: Ash.Query.filter(query, enabled == false)
  defp maybe_filter_by_enabled(query, _), do: query

  defp maybe_filter_by_scheduled(query, "all"), do: query

  defp maybe_filter_by_scheduled(query, "scheduled"),
    do: Ash.Query.filter(query, schedule_enabled == true)

  defp maybe_filter_by_scheduled(query, "not_scheduled"),
    do: Ash.Query.filter(query, schedule_enabled == false)

  defp maybe_filter_by_scheduled(query, _), do: query

  defp maybe_filter_by_search(query, nil), do: query
  defp maybe_filter_by_search(query, ""), do: query

  defp maybe_filter_by_search(query, search_term) do
    search = "%#{search_term}%"
    Ash.Query.filter(query, ilike(name, ^search) or ilike(description, ^search))
  end

  defp load_scenario_executions(socket, scenario_id) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    Logger.debug("[Scenarios] Loading last 10 executions for scenario #{scenario_id}")

    try do
      executions =
        ScenarioExecution
        |> Ash.Query.filter(scenario_id == ^scenario_id)
        |> Ash.Query.sort(inserted_at: :desc)
        |> Ash.Query.limit(10)
        |> Ash.read!(actor: current_user, tenant: tenant_id, authorize?: false)

      Logger.debug(
        "[Scenarios] Loaded #{length(executions)} executions for scenario #{scenario_id}"
      )

      scenario_executions = Map.put(socket.assigns.scenario_executions, scenario_id, executions)
      assign(socket, :scenario_executions, scenario_executions)
    rescue
      e ->
        Logger.error(
          "[Scenarios] Failed to load executions for scenario #{scenario_id}: #{inspect(e)}"
        )

        scenario_executions = Map.put(socket.assigns.scenario_executions, scenario_id, [])
        assign(socket, :scenario_executions, scenario_executions)
    end
  end

  defp prepare_scenario_params(params) do
    params
    |> Map.update("enabled", true, fn v -> v == "true" end)
    |> Map.update("schedule_enabled", false, fn v -> v == "true" end)
    |> Map.update("webhook_enabled", false, fn v -> v == "true" end)
    |> Map.update("steps", [], &decode_json/1)
    |> Map.update("failure_mode", :stop_on_first_failure, &parse_failure_mode/1)
  end

  defp decode_json(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> decoded
      _ -> []
    end
  end

  defp decode_json(value) when is_list(value), do: value
  defp decode_json(_), do: []

  defp parse_failure_mode("continue_all_steps"), do: :continue_all_steps
  defp parse_failure_mode(:continue_all_steps), do: :continue_all_steps
  defp parse_failure_mode(_), do: :stop_on_first_failure

  defp generate_webhook_token do
    :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
  end

  # Public helpers for template

  def format_step_type("enable_mock"), do: "Enable Mock"
  def format_step_type("disable_mock"), do: "Disable Mock"
  def format_step_type("run_request"), do: "Run Request"
  def format_step_type("verify_assert"), do: "Verify Assert"
  def format_step_type("wait_ms"), do: "Wait"
  def format_step_type(type), do: type

  def step_type_color("enable_mock"), do: "bg-green-500/20 text-green-400"
  def step_type_color("disable_mock"), do: "bg-yellow-500/20 text-yellow-400"
  def step_type_color("run_request"), do: "bg-blue-500/20 text-blue-400"
  def step_type_color("verify_assert"), do: "bg-purple-500/20 text-purple-400"
  def step_type_color("wait_ms"), do: "bg-gray-500/20 text-gray-400"
  def step_type_color(_), do: "bg-gray-500/20 text-gray-400"

  def execution_result_color(:success), do: "text-green-400"
  def execution_result_color(:partial_success), do: "text-yellow-400"
  def execution_result_color(:failure), do: "text-red-400"
  def execution_result_color(:error), do: "text-red-400"
  def execution_result_color(_), do: "text-gray-400"

  def failure_mode_label(:stop_on_first_failure), do: "Stop on Failure"
  def failure_mode_label(:continue_all_steps), do: "Continue All"
  def failure_mode_label(_), do: "Stop on Failure"
end
