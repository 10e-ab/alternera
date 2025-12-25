defmodule ReactiveProxyWeb.ScenariosLive do
  @moduledoc """
  LiveView for managing test scenarios.
  """

  use ReactiveProxyWeb, :live_view
  require Logger
  require Ash.Query
  import ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxy.Testing.{Environment, Scenario, ScenarioExecution, ScenarioExecutor, Test}
  alias ReactiveProxyWeb.{JsonFormatter, XmlFormatter}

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
      |> assign(:scenario_tests, %{})
      |> assign(:selected_execution, nil)
      |> assign(:current_page, 1)
      |> assign(:per_page, @page_size)
      |> assign(:total_pages, 0)
      |> assign(:show_editor, false)
      |> assign(:selected_scenario, nil)
      |> assign(:timezone, "UTC")
      |> assign(:filter_enabled, "all")
      |> assign(:filter_scheduled, "all")
      |> assign(:search_term, "")
      |> assign(:editing_steps, [])
      |> assign(:available_tests, [])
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
        |> assign(:editing_steps, normalize_steps(scenario.steps || []))
        |> assign(:available_tests, load_available_tests(socket))
        |> assign(:available_environments, load_available_environments(socket))
        |> assign(:selected_environment_ids, scenario.environment_ids || [])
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
      webhook_enabled: false,
      environment_ids: []
    })
    |> assign(:editing_steps, [])
    |> assign(:available_tests, load_available_tests(socket))
    |> assign(:available_environments, load_available_environments(socket))
    |> assign(:selected_environment_ids, [])
    |> assign(:show_editor, true)
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:page_title, "Scenarios")
    |> assign(:selected_scenario, nil)
    |> assign(:editing_steps, [])
    |> assign(:available_tests, [])
    |> assign(:available_environments, [])
    |> assign(:selected_environment_ids, [])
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

  # Handle expand from RowExpander hook (clicking on row)
  def handle_event("client_expanded_row", %{"id" => scenario_id}, socket) do
    Logger.debug("[Scenarios] client_expanded_row received for scenario_id=#{scenario_id}")

    expanded_rows = socket.assigns.expanded_rows
    scenario_executions = socket.assigns.scenario_executions

    updated_expanded = MapSet.put(expanded_rows, scenario_id)
    socket = assign(socket, :expanded_rows, updated_expanded)

    # Load executions and tests if not already loaded
    already_loaded = Map.has_key?(scenario_executions, scenario_id)

    Logger.debug(
      "[Scenarios] Already loaded=#{already_loaded}, keys=#{inspect(Map.keys(scenario_executions))}"
    )

    socket =
      if already_loaded do
        socket
      else
        # Load scenario first (needed for both executions refresh and tests)
        case get_scenario_by_id(socket, scenario_id) do
          {:ok, scenario} ->
            socket
            |> load_scenario_executions(scenario_id)
            |> load_scenario_tests(scenario)
            # Re-insert the scenario into stream to trigger re-render with loaded data
            |> stream_insert(:scenarios, scenario)

          _ ->
            load_scenario_executions(socket, scenario_id)
        end
      end

    {:noreply, socket}
  end

  # Handle collapse from RowExpander hook (clicking collapse button or row)
  def handle_event("client_collapsed_row", %{"id" => scenario_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    updated_expanded = MapSet.delete(expanded_rows, scenario_id)

    {:noreply, assign(socket, :expanded_rows, updated_expanded)}
  end

  def handle_event("show_execution_details", %{"execution-id" => execution_id}, socket) do
    # Find the execution in our cached executions
    execution =
      socket.assigns.scenario_executions
      |> Map.values()
      |> List.flatten()
      |> Enum.find(&(to_string(&1.id) == execution_id))

    {:noreply, assign(socket, :selected_execution, execution)}
  end

  def handle_event("close_execution_details", _, socket) do
    {:noreply, assign(socket, :selected_execution, nil)}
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

  # Track form changes to preserve values when adding steps
  def handle_event("validate_scenario", %{"scenario" => scenario_params}, socket) do
    selected_scenario = socket.assigns.selected_scenario

    updated_scenario =
      selected_scenario
      |> Map.put(:name, Map.get(scenario_params, "name", selected_scenario.name))
      |> Map.put(
        :description,
        Map.get(scenario_params, "description", selected_scenario.description)
      )
      |> Map.put(
        :failure_mode,
        parse_failure_mode(Map.get(scenario_params, "failure_mode", "stop_on_first_failure"))
      )

    {:noreply, assign(socket, :selected_scenario, updated_scenario)}
  end

  # Step manipulation events
  def handle_event("add_step", _, socket) do
    steps = socket.assigns.editing_steps
    new_order = length(steps) + 1

    new_step = %{
      "order" => new_order,
      "step_type" => "enable_mock",
      "test_id" => nil,
      "name" => "",
      "continue_on_failure" => false,
      "config" => %{}
    }

    {:noreply, assign(socket, :editing_steps, steps ++ [new_step])}
  end

  def handle_event("remove_step", %{"index" => index_str}, socket) do
    index = String.to_integer(index_str)
    steps = socket.assigns.editing_steps

    updated_steps =
      steps
      |> List.delete_at(index)
      |> reorder_steps()

    {:noreply, assign(socket, :editing_steps, updated_steps)}
  end

  def handle_event("reorder_step", %{"from_index" => from_idx, "to_index" => to_idx}, socket) do
    steps = socket.assigns.editing_steps

    # Remove from old position and insert at new position
    {step, remaining} = List.pop_at(steps, from_idx)
    updated_steps = List.insert_at(remaining, to_idx, step) |> reorder_steps()

    {:noreply, assign(socket, :editing_steps, updated_steps)}
  end

  def handle_event("toggle_step_enabled", %{"index" => index_str}, socket) do
    index = String.to_integer(index_str)
    steps = socket.assigns.editing_steps
    step = Enum.at(steps, index)
    # Default to enabled if not set
    current_enabled = Map.get(step, "enabled", true)
    updated_step = Map.put(step, "enabled", !current_enabled)
    updated_steps = List.replace_at(steps, index, updated_step)
    {:noreply, assign(socket, :editing_steps, updated_steps)}
  end

  def handle_event("toggle_schedule_enabled", _, socket) do
    selected = socket.assigns.selected_scenario
    updated = update_scenario_field(selected, :schedule_enabled, !selected.schedule_enabled)
    {:noreply, assign(socket, :selected_scenario, updated)}
  end

  def handle_event("toggle_webhook_enabled", _, socket) do
    selected = socket.assigns.selected_scenario
    updated = update_scenario_field(selected, :webhook_enabled, !selected.webhook_enabled)
    {:noreply, assign(socket, :selected_scenario, updated)}
  end

  def handle_event("toggle_step_continue_on_failure", %{"index" => index_str}, socket) do
    index = String.to_integer(index_str)
    steps = socket.assigns.editing_steps
    step = Enum.at(steps, index)
    updated_step = Map.put(step, "continue_on_failure", !step["continue_on_failure"])
    updated_steps = List.replace_at(steps, index, updated_step)
    {:noreply, assign(socket, :editing_steps, updated_steps)}
  end

  def handle_event("update_step_field", %{"step" => step_params}, socket) do
    # Params come as %{"step" => %{"0" => %{"test_id" => "uuid"}}}
    [{index_str, field_map}] = Map.to_list(step_params)
    [{field, value}] = Map.to_list(field_map)

    index = String.to_integer(index_str)
    steps = socket.assigns.editing_steps
    step = Enum.at(steps, index)

    updated_step =
      case field do
        "step_type" ->
          # Clear test_id when step_type changes (old test might not be valid for new type)
          if value != step["step_type"] do
            step
            |> Map.put("step_type", value)
            |> Map.put("test_id", nil)
          else
            Map.put(step, "step_type", value)
          end

        "test_id" ->
          Map.put(step, "test_id", if(value == "", do: nil, else: value))

        "name" ->
          Map.put(step, "name", value)

        "duration_ms" ->
          duration = parse_int(value, 1000)
          Map.put(step, "config", %{"duration_ms" => duration})

        _ ->
          step
      end

    updated_steps = List.replace_at(steps, index, updated_step)
    {:noreply, assign(socket, :editing_steps, updated_steps)}
  end

  def handle_event("save_scenario", %{"scenario" => scenario_params}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    selected_scenario = socket.assigns.selected_scenario
    editing_steps = socket.assigns.editing_steps
    selected_environment_ids = socket.assigns.selected_environment_ids

    # Prepare scenario params with editing_steps and environment_ids
    scenario_params =
      scenario_params
      |> Map.put("steps", editing_steps)
      |> Map.put("environment_ids", selected_environment_ids)
      |> prepare_scenario_params()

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

  def handle_event("toggle_environment", %{"env-id" => env_id}, socket) do
    selected_ids = socket.assigns.selected_environment_ids

    updated_ids =
      if env_id in selected_ids do
        List.delete(selected_ids, env_id)
      else
        selected_ids ++ [env_id]
      end

    {:noreply, assign(socket, :selected_environment_ids, updated_ids)}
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

    # Refresh executions if this scenario is expanded
    socket =
      if MapSet.member?(socket.assigns.expanded_rows, scenario_id) do
        refresh_scenario_executions(socket, scenario_id)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:scenario_error, scenario_id, error}, socket) do
    Logger.error("[Scenarios] Scenario #{scenario_id} failed to execute: #{inspect(error)}")
    socket = notify_error(socket, "Failed to execute scenario")
    {:noreply, socket}
  end

  def handle_info({:scenario_execution, scenario_id, _execution_result}, socket) do
    # Reload scenarios to update last_execution_result indicator
    socket = load_scenarios(socket)

    # Refresh executions if this scenario is expanded
    # Note: expanded_rows uses string keys (from HTML phx-value-scenario-id)
    scenario_id_string = to_string(scenario_id)

    socket =
      if MapSet.member?(socket.assigns.expanded_rows, scenario_id_string) do
        refresh_scenario_executions(socket, scenario_id_string)
      else
        socket
      end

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

  defp get_scenario_by_id(socket, scenario_id) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    Ash.get(Scenario, scenario_id,
      actor: current_user,
      tenant: tenant_id
    )
  end

  # Refresh executions for an expanded scenario (after running)
  defp refresh_scenario_executions(socket, scenario_id) do
    # Force reload by removing from cache first
    scenario_executions = Map.delete(socket.assigns.scenario_executions, scenario_id)
    socket = assign(socket, :scenario_executions, scenario_executions)

    # Load fresh executions
    socket = load_scenario_executions(socket, scenario_id)

    # Re-insert scenario into stream to trigger re-render
    case get_scenario_by_id(socket, scenario_id) do
      {:ok, scenario} -> stream_insert(socket, :scenarios, scenario)
      _ -> socket
    end
  end

  # Load tests referenced by scenario steps for display
  defp load_scenario_tests(socket, scenario) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    steps = scenario.steps || []
    test_ids = steps |> Enum.map(& &1["test_id"]) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    if test_ids == [] do
      socket
    else
      try do
        tests =
          Test
          |> Ash.Query.filter(id in ^test_ids)
          |> Ash.read!(actor: current_user, tenant: tenant_id, authorize?: false)

        tests_by_id =
          tests
          |> Enum.reduce(%{}, fn test, acc ->
            # Extract URL from conditions for mocks/spies, or use target_url for probes
            url = extract_test_url(test)

            Map.put(acc, to_string(test.id), %{
              name: test.name,
              type: test.type,
              url: url
            })
          end)

        # Merge with existing scenario_tests
        scenario_tests =
          Map.merge(
            socket.assigns[:scenario_tests] || %{},
            tests_by_id
          )

        assign(socket, :scenario_tests, scenario_tests)
      rescue
        e ->
          Logger.error("[Scenarios] Failed to load tests for scenario: #{inspect(e)}")
          socket
      end
    end
  end

  defp prepare_scenario_params(params) do
    params
    |> Map.update("enabled", true, fn v -> v == "true" end)
    |> Map.update("schedule_enabled", false, fn v -> v == "true" end)
    |> Map.update("webhook_enabled", false, fn v -> v == "true" end)
    |> Map.update("steps", [], &normalize_steps_for_save/1)
    |> Map.update("failure_mode", :stop_on_first_failure, &parse_failure_mode/1)
  end

  defp normalize_steps_for_save(steps) when is_list(steps) do
    steps
    |> Enum.with_index(1)
    |> Enum.map(fn {step, idx} ->
      step
      |> Map.put("order", idx)
      |> Map.update("test_id", nil, fn
        "" -> nil
        nil -> nil
        id -> id
      end)
    end)
  end

  defp normalize_steps_for_save(_), do: []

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
  def format_step_type("verify_mock"), do: "Verify Mock"
  def format_step_type("verify_spy"), do: "Verify Spy"
  def format_step_type("verify_assert"), do: "Verify Spy"
  def format_step_type("wait_ms"), do: "Wait"
  def format_step_type(type), do: type

  def step_type_color("enable_mock"), do: "bg-green-500/20 text-green-400"
  def step_type_color("disable_mock"), do: "bg-yellow-500/20 text-yellow-400"
  def step_type_color("run_request"), do: "bg-blue-500/20 text-blue-400"
  def step_type_color("verify_mock"), do: "bg-purple-500/20 text-purple-400"
  def step_type_color("verify_spy"), do: "bg-cyan-500/20 text-cyan-400"
  def step_type_color("verify_assert"), do: "bg-cyan-500/20 text-cyan-400"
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

  def get_test_info(scenario_tests, test_id) when is_binary(test_id) do
    Map.get(scenario_tests, test_id, %{})
  end

  def get_test_info(scenario_tests, test_id) do
    Map.get(scenario_tests, to_string(test_id), %{})
  end

  # Extract URL from test - either target_url for probes or from conditions for mocks/spies
  defp extract_test_url(test) do
    cond do
      # Probes have target_url
      test.target_url && test.target_url != "" ->
        test.target_url

      # Mocks/spies have conditions with URL pattern
      is_map(test.conditions) ->
        extract_url_from_conditions(test.conditions)

      true ->
        nil
    end
  end

  defp extract_url_from_conditions(conditions) when is_map(conditions) do
    # Look through conditions for URL-related ones
    conditions
    |> Map.values()
    |> Enum.find_value(fn condition ->
      case condition do
        %{"type" => "url", "pattern" => pattern} when is_binary(pattern) ->
          pattern

        %{"type" => "url_path", "pattern" => pattern} when is_binary(pattern) ->
          pattern

        %{"type" => "host", "pattern" => pattern} when is_binary(pattern) ->
          pattern

        _ ->
          nil
      end
    end)
  end

  defp extract_url_from_conditions(_), do: nil

  # Step editor helpers

  defp load_available_tests(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    try do
      Test
      |> Ash.Query.sort(name: :asc)
      |> Ash.read!(actor: current_user, tenant: tenant_id, authorize?: false)
      |> Enum.map(fn test ->
        %{id: test.id, name: test.name, type: test.type, enabled: test.enabled}
      end)
    rescue
      _ -> []
    end
  end

  defp load_available_environments(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    try do
      Environment
      |> Ash.Query.sort(name: :asc)
      |> Ash.read!(actor: current_user, tenant: tenant_id, authorize?: false)
      |> Enum.map(fn env ->
        %{id: env.id, name: env.name}
      end)
    rescue
      _ -> []
    end
  end

  defp normalize_steps(steps) when is_list(steps) do
    steps
    |> Enum.sort_by(fn step -> step["order"] || 0 end)
    |> Enum.map(fn step ->
      %{
        "order" => step["order"] || 1,
        "step_type" => step["step_type"] || "enable_mock",
        "test_id" => step["test_id"],
        "name" => step["name"] || "",
        "continue_on_failure" => step["continue_on_failure"] || false,
        "config" => step["config"] || %{}
      }
    end)
  end

  defp normalize_steps(_), do: []

  defp reorder_steps(steps) do
    steps
    |> Enum.with_index(1)
    |> Enum.map(fn {step, idx} -> Map.put(step, "order", idx) end)
  end

  # Helper to update a field on selected_scenario (works with both map and struct)
  defp update_scenario_field(scenario, field, value) when is_map(scenario) do
    if is_struct(scenario) do
      Map.put(scenario, field, value)
    else
      Map.put(scenario, field, value)
    end
  end

  defp parse_int(val, default) when is_binary(val) do
    case Integer.parse(val) do
      {num, _} -> num
      :error -> default
    end
  end

  defp parse_int(val, _default) when is_integer(val), do: val
  defp parse_int(_, default), do: default

  # Helper to get test name from available tests
  def get_test_name(available_tests, test_id) do
    test_id_str = if test_id, do: to_string(test_id), else: nil

    case Enum.find(available_tests, fn t -> to_string(t.id) == test_id_str end) do
      nil -> test_id || "Select a test"
      test -> test.name
    end
  end

  # Helper to filter tests by step type
  def tests_for_step_type(available_tests, step_type) do
    case step_type do
      "enable_mock" -> Enum.filter(available_tests, &(&1.type == :mock))
      "disable_mock" -> Enum.filter(available_tests, &(&1.type == :mock))
      "run_request" -> Enum.filter(available_tests, &(&1.type == :probe))
      # For verify steps, only show enabled tests
      "verify_mock" -> Enum.filter(available_tests, &(&1.type == :mock && &1.enabled))
      "verify_spy" -> Enum.filter(available_tests, &(&1.type == :spy && &1.enabled))
      _ -> []
    end
  end

  def step_needs_test?(step_type) do
    step_type in ["enable_mock", "disable_mock", "run_request", "verify_mock", "verify_spy"]
  end

  def step_needs_duration?(step_type) do
    step_type == "wait_ms"
  end

  # Helper to extract content-type from headers map
  def get_content_type(nil), do: nil

  def get_content_type(headers) when is_map(headers) do
    # Headers may have different case keys
    headers["content-type"] || headers["Content-Type"] || nil
  end

  def get_content_type(_), do: nil

  # Helper to prettify JSON or XML content (uses same logic as HTTP exchanges)
  def prettify_body(content, headers \\ nil)
  def prettify_body(nil, _), do: nil
  def prettify_body("", _), do: ""

  def prettify_body(content, headers) when is_binary(content) do
    content_type = get_content_type(headers) || ""

    cond do
      JsonFormatter.json_content?(content_type, content) ->
        case JsonFormatter.prettify_json(content) do
          {:ok, prettified} -> prettified
          _ -> content
        end

      XmlFormatter.xml_content?(content_type, content) ->
        case XmlFormatter.prettify_xml(content) do
          {:ok, prettified} -> prettified
          _ -> content
        end

      true ->
        content
    end
  end

  def prettify_body(content, _), do: content

  # Format datetime as relative time (e.g., "5m ago")
  defp format_relative_time(nil), do: "N/A"

  defp format_relative_time(datetime) do
    now = DateTime.utc_now()
    diff_seconds = DateTime.diff(now, datetime, :second)

    cond do
      diff_seconds < 60 ->
        "#{diff_seconds}s ago"

      diff_seconds < 3600 ->
        minutes = div(diff_seconds, 60)
        "#{minutes}m ago"

      diff_seconds < 86_400 ->
        hours = div(diff_seconds, 3600)
        "#{hours}h ago"

      true ->
        days = div(diff_seconds, 86_400)
        "#{days}d ago"
    end
  end
end
