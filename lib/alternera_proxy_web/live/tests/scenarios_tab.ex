defmodule AlterneraProxyWeb.Tests.ScenariosTab do
  @moduledoc """
  LiveComponent for managing test scenarios.
  Extracted from ScenariosLive for integration into TestsLive.
  """

  use AlterneraProxyWeb, :live_component
  require Logger
  require Ash.Query
  alias AlterneraProxy.Testing.{Environment, Scenario, ScenarioExecution, ScenarioExecutor, Test}
  alias AlterneraProxyWeb.{JsonFormatter, XmlFormatter}
  alias AlterneraProxyWeb.Live.Shared.ExpansionIds
  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraProxyWeb.TestWriteAccess

  @page_size 20

  # URL param carrying the expanded SCENARIO rows, so row expansion survives
  # modals, navigation away and back, and reloads. Handled by TestsLive's
  # `{:row_expansion_changed, key, set}` clause; the initial value arrives as the
  # `initial_expanded` assign from the parent template.
  @row_expanded_param "scenarios_expanded"

  # URL params carrying the filters and the page, so a reload or a shared
  # link shows the same rows. Read once on first init from the `url_params`
  # assign; republished after every load (see `notify_url_params/1`).
  @search_param "scenarios_search"
  @status_param "scenarios_status"
  @schedule_param "scenarios_schedule"
  @page_param "scenarios_page"

  @status_values ~w(all enabled disabled)
  @schedule_values ~w(all scheduled not_scheduled)

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:can_create_test, false)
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
     |> assign(:filters_collapsed, false)
     |> assign(:filter_enabled, "all")
     |> assign(:filter_scheduled, "all")
     |> assign(:search_term, "")
     |> assign(:editing_steps, [])
     |> assign(:available_tests, [])
     |> assign(:available_environments, [])
     |> assign(:selected_environment_ids, [])
     |> stream(:scenarios, [], reset: true)}
  end

  @impl true
  def update(assigns, socket) do
    # Handle expand/collapse forwarded from parent LiveView
    socket =
      cond do
        Map.has_key?(assigns, :expanded_row_id) && assigns[:action] == :expand ->
          handle_row_expand(socket, assigns.expanded_row_id)

        Map.has_key?(assigns, :collapsed_row_id) && assigns[:action] == :collapse ->
          handle_row_collapse(socket, assigns.collapsed_row_id)

        Map.has_key?(assigns, :execution_finished) ->
          handle_execution_finished(socket, assigns.execution_finished)

        true ->
          apply_assigns(socket, assigns)
      end

    {:ok, socket}
  end

  # Normal update: copy the parent's assigns, initialise once, then apply the
  # live action (edit/new/index).
  defp apply_assigns(socket, assigns) do
    socket
    |> assign(:tenant_id, assigns.tenant_id)
    |> assign(:current_user, assigns.current_user)
    |> assign(:timezone, assigns[:timezone] || "UTC")
    |> assign(:live_action, assigns[:live_action] || :index)
    |> assign(:scenario_id, assigns[:scenario_id])
    |> assign_run_access(assigns[:can_create_test] == true)
    |> initialize_once(assigns)
    |> then(&apply_action(&1, &1.assigns.live_action, assigns[:scenario_id]))
  end

  defp initialize_once(%{assigns: %{initialized: true}} = socket, _assigns), do: socket

  # Restore the expanded rows from the URL once, on first init only — later
  # updates must not clobber the live local state. This runs before
  # load_scenarios/1 so restored rows render expanded.
  defp initialize_once(socket, assigns) do
    socket
    |> assign(:initialized, true)
    |> assign(:expanded_rows, parse_comma_set(assigns[:initial_expanded]))
    |> apply_url_params(assigns[:url_params] || %{})
    |> subscribe_to_updates()
    |> load_scenarios()
  end

  # A run of `scenario_id` finished (forwarded by the parent from the
  # `tenant:<id>:scenarios` broadcast). The row's Last Run column and, when its
  # executions were already loaded, the expanded panel's list are stale: reload
  # both. Executions first, so the stream reset renders the fresh list.
  defp handle_execution_finished(socket, scenario_id) do
    scenario_id_str = to_string(scenario_id)

    socket =
      if Map.has_key?(socket.assigns.scenario_executions, scenario_id_str) do
        load_scenario_executions(socket, scenario_id_str)
      else
        socket
      end

    load_scenarios(socket)
  end

  # Read by the page at mount and on a tenant change (TestWriteAccess), the
  # same assign the tests list gets: running a scenario by hand needs the role
  # that creates tests. The Run button sits in the stream's rows, which only
  # render when streamed, so a changed answer streams them again.
  defp assign_run_access(socket, can_create_test) do
    changed? = socket.assigns.can_create_test != can_create_test
    socket = assign(socket, :can_create_test, can_create_test)

    if changed? and socket.assigns.initialized, do: load_scenarios(socket), else: socket
  end

  defp start_scenario_run(scenario_id, current_user, tenant_id) do
    liveview_pid = self()

    send(self(), {:scenarios_tab_notify, :info, "Running scenario..."})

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

        {:error, error} ->
          Logger.warning(
            "[ScenariosTab] Failed to load scenario for execution #{scenario_id}: #{inspect(error)}"
          )

          send(liveview_pid, {:scenario_error, scenario_id, :not_found})
      end
    end)
  end

  # Handle row expand forwarded from parent LiveView via send_update
  defp handle_row_expand(socket, scenario_id) do
    scenario_id_str = to_string(scenario_id)
    Logger.debug("[ScenariosTab] handle_row_expand received for scenario_id=#{scenario_id_str}")

    expanded_rows = socket.assigns.expanded_rows
    scenario_executions = socket.assigns.scenario_executions

    updated_expanded = MapSet.put(expanded_rows, scenario_id_str)
    notify_row_expansion(updated_expanded)
    socket = assign(socket, :expanded_rows, updated_expanded)

    # Load executions and tests if not already loaded
    already_loaded = Map.has_key?(scenario_executions, scenario_id_str)

    Logger.debug(
      "[ScenariosTab] Already loaded=#{already_loaded}, keys=#{inspect(Map.keys(scenario_executions))}"
    )

    if already_loaded do
      socket
    else
      # Load scenario first (needed for both executions refresh and tests)
      case get_scenario_by_id(socket, scenario_id_str) do
        {:ok, scenario} ->
          socket
          |> load_scenario_executions(scenario_id_str)
          |> load_scenario_tests(scenario)
          # Re-insert the scenario into stream to trigger re-render with loaded data
          |> stream_insert(:scenarios, scenario)

        _ ->
          load_scenario_executions(socket, scenario_id_str)
      end
    end
  end

  # Handle row collapse forwarded from parent LiveView via send_update
  defp handle_row_collapse(socket, scenario_id) do
    scenario_id_str = to_string(scenario_id)
    expanded_rows = socket.assigns.expanded_rows
    updated_expanded = MapSet.delete(expanded_rows, scenario_id_str)

    notify_row_expansion(updated_expanded)
    assign(socket, :expanded_rows, updated_expanded)
  end

  # Publishes the expanded rows to the parent so they land in the URL.
  defp notify_row_expansion(expanded_rows) do
    send(self(), {:row_expansion_changed, @row_expanded_param, expanded_rows})
  end

  # Values outside a select's options fall back to its default, so a
  # hand-edited URL shows a filter the panel can display.
  defp apply_url_params(socket, params) do
    socket
    |> assign(:search_term, params[@search_param] || "")
    |> assign(:filter_enabled, allowed(params[@status_param], @status_values))
    |> assign(:filter_scheduled, allowed(params[@schedule_param], @schedule_values))
    |> assign(:current_page, parse_page(params[@page_param]))
  end

  defp allowed(value, values), do: if(value in values, do: value, else: "all")

  defp parse_page(value) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page > 1 -> page
      _ -> 1
    end
  end

  defp parse_page(_value), do: 1

  # Sent after every load, which is also where a page past the end has been
  # clamped, so the URL always names the rows on screen. Defaults are sent as
  # nil, which drops the param; the parent patches only when the URL changes.
  defp notify_url_params(socket) do
    %{
      search_term: search,
      filter_enabled: status,
      filter_scheduled: schedule,
      current_page: page
    } = socket.assigns

    send(
      self(),
      {:scenarios_tab_params_changed,
       %{
         @search_param => if(search != "", do: search),
         @status_param => if(status != "all", do: status),
         @schedule_param => if(schedule != "all", do: schedule),
         @page_param => if(page > 1, do: to_string(page))
       }}
    )

    socket
  end

  defp parse_comma_set(nil), do: MapSet.new()
  defp parse_comma_set(""), do: MapSet.new()

  defp parse_comma_set(str) when is_binary(str),
    do: str |> String.split(",", trim: true) |> MapSet.new()

  defp parse_comma_set(_), do: MapSet.new()

  defp subscribe_to_updates(socket) do
    tenant_id = socket.assigns.tenant_id

    if Phoenix.LiveView.connected?(socket) do
      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "tenant:#{tenant_id}:scenarios")
    end

    socket
  end

  defp open_editor(socket, scenario_id) do
    case Ash.get(Scenario, scenario_id,
           actor: socket.assigns.current_user,
           tenant: socket.assigns.tenant_id
         ) do
      {:ok, scenario} ->
        socket
        |> assign(:selected_scenario, scenario)
        |> assign(:editing_steps, normalize_steps(scenario.steps || []))
        |> assign(:available_tests, load_available_tests(socket))
        |> assign(:available_environments, load_available_environments(socket))
        |> assign(:selected_environment_ids, scenario.environment_ids || [])
        |> assign(:show_editor, true)

      {:error, error} ->
        Logger.warning(
          "[ScenariosTab] Scenario not found for edit #{scenario_id}: #{inspect(error)}"
        )

        send(self(), {:scenarios_tab_error, "Scenario not found"})
        socket
    end
  end

  # The editor shows the webhook token, which runs the scenario as a manual
  # run would, so opening it needs the same role (the token is also withheld
  # from other roles by the resource's field policy).
  defp apply_action(socket, :edit, scenario_id) when not is_nil(scenario_id) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        open_editor(socket, scenario_id)

      access ->
        TestWriteAccess.log_refusal("ScenariosTab edit", user, tenant_id, access)

        send(
          self(),
          {:scenarios_tab_error, TestWriteAccess.refusal_message(access, "edit scenarios")}
        )

        socket
    end
  end

  defp apply_action(socket, :new, _) do
    socket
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

  defp apply_action(socket, :index, _) do
    socket
    |> assign(:selected_scenario, nil)
    |> assign(:editing_steps, [])
    |> assign(:available_tests, [])
    |> assign(:available_environments, [])
    |> assign(:selected_environment_ids, [])
    |> assign(:show_editor, false)
  end

  defp apply_action(socket, _, _), do: socket

  # A manual run sends each probe step's saved request with the bearer token
  # of a matching auth profile, so it needs the role that creates tests. The
  # role is read again here rather than taken from `@can_create_test`: it can
  # change while the page is open, and the row leaving Run out for everyone
  # else stops nobody from pushing the event.
  @impl true
  def handle_event("run_scenario", %{"scenario-id" => scenario_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    case TestWriteAccess.check(current_user, tenant_id) do
      :granted ->
        start_scenario_run(scenario_id, current_user, tenant_id)

      access ->
        TestWriteAccess.log_refusal("ScenariosTab run_scenario", current_user, tenant_id, access)
        message = TestWriteAccess.refusal_message(access, "run scenarios")
        send(self(), {:scenarios_tab_notify, :error, message})
    end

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
          send(
            self(),
            {:scenarios_tab_notify, :success,
             "Scenario #{if(updated_scenario.enabled, do: "enabled", else: "disabled")}"}
          )

          {:noreply, load_scenarios(socket)}

        {:error, changeset} ->
          Logger.error("Failed to toggle scenario: #{inspect(changeset)}")
          send(self(), {:scenarios_tab_notify, :error, "Failed to toggle scenario"})
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Scenario not found with ID: #{scenario_id}")
        send(self(), {:scenarios_tab_notify, :error, "Scenario not found"})
        {:noreply, socket}

      e ->
        Logger.error("Exception in toggle_enabled: #{inspect(e)}")

        send(
          self(),
          {:scenarios_tab_notify, :error, "An error occurred while toggling the scenario"}
        )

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
          send(self(), {:scenarios_tab_notify, :success, "Scenario deleted"})
          {:noreply, load_scenarios(socket)}

        {:error, error} ->
          Logger.error("Failed to delete scenario: #{inspect(error)}")
          send(self(), {:scenarios_tab_notify, :error, "Failed to delete scenario"})
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Scenario not found with ID: #{scenario_id}")
        send(self(), {:scenarios_tab_notify, :error, "Scenario not found"})
        {:noreply, socket}

      e ->
        Logger.error("Exception in delete_scenario: #{inspect(e)}")

        send(
          self(),
          {:scenarios_tab_notify, :error, "An error occurred while deleting the scenario"}
        )

        {:noreply, socket}
    end
  end

  def handle_event("toggle_expand", %{"scenario-id" => scenario_id}, socket) do
    scenario_id_str = to_string(scenario_id)
    expanded_rows = socket.assigns.expanded_rows
    scenario_executions = socket.assigns.scenario_executions

    is_expanding = not MapSet.member?(expanded_rows, scenario_id_str)

    updated_expanded =
      if is_expanding do
        MapSet.put(expanded_rows, scenario_id_str)
      else
        MapSet.delete(expanded_rows, scenario_id_str)
      end

    notify_row_expansion(updated_expanded)
    socket = assign(socket, :expanded_rows, updated_expanded)

    # Load executions when expanding (if not already loaded)
    socket =
      if is_expanding and not Map.has_key?(scenario_executions, scenario_id_str) do
        load_scenario_executions(socket, scenario_id_str)
      else
        socket
      end

    {:noreply, socket}
  end

  # Handle expand from RowExpander hook (clicking on row)
  def handle_event("client_expanded_row", %{"id" => scenario_id}, socket) do
    scenario_id_str = to_string(scenario_id)
    Logger.debug("[ScenariosTab] client_expanded_row received for scenario_id=#{scenario_id_str}")

    expanded_rows = socket.assigns.expanded_rows
    scenario_executions = socket.assigns.scenario_executions

    updated_expanded = MapSet.put(expanded_rows, scenario_id_str)
    notify_row_expansion(updated_expanded)
    socket = assign(socket, :expanded_rows, updated_expanded)

    # Load executions and tests if not already loaded
    already_loaded = Map.has_key?(scenario_executions, scenario_id_str)

    Logger.debug(
      "[ScenariosTab] Already loaded=#{already_loaded}, keys=#{inspect(Map.keys(scenario_executions))}"
    )

    socket =
      if already_loaded do
        socket
      else
        # Load scenario first (needed for both executions refresh and tests)
        case get_scenario_by_id(socket, scenario_id_str) do
          {:ok, scenario} ->
            socket
            |> load_scenario_executions(scenario_id_str)
            |> load_scenario_tests(scenario)
            # Re-insert the scenario into stream to trigger re-render with loaded data
            |> stream_insert(:scenarios, scenario)

          _ ->
            load_scenario_executions(socket, scenario_id_str)
        end
      end

    {:noreply, socket}
  end

  # Handle collapse from RowExpander hook (clicking collapse button or row)
  def handle_event("client_collapsed_row", %{"id" => scenario_id}, socket) do
    scenario_id_str = to_string(scenario_id)
    expanded_rows = socket.assigns.expanded_rows
    updated_expanded = MapSet.delete(expanded_rows, scenario_id_str)

    notify_row_expansion(updated_expanded)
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

  # The panel's form sends every field on each change, so one handler reads
  # them all; a field missing from the payload keeps its current value.
  def handle_event("update_filters", params, socket) do
    socket =
      socket
      |> assign(:search_term, params["search"] || socket.assigns.search_term)
      |> assign(
        :filter_enabled,
        allowed(params["filter_enabled"] || socket.assigns.filter_enabled, @status_values)
      )
      |> assign(
        :filter_scheduled,
        allowed(params["filter_scheduled"] || socket.assigns.filter_scheduled, @schedule_values)
      )
      |> assign(:current_page, 1)
      |> load_scenarios()

    {:noreply, socket}
  end

  def handle_event("go_to_page", %{"page" => page}, socket) do
    socket =
      socket
      |> assign(:current_page, parse_page(page))
      |> load_scenarios()

    {:noreply, socket}
  end

  def handle_event("toggle_filters", _, socket) do
    {:noreply, assign(socket, :filters_collapsed, !socket.assigns.filters_collapsed)}
  end

  def handle_event("clear_filters", _, socket) do
    socket =
      socket
      |> assign(:filter_enabled, "all")
      |> assign(:filter_scheduled, "all")
      |> assign(:search_term, "")
      |> assign(:current_page, 1)
      |> load_scenarios()

    {:noreply, socket}
  end

  def handle_event("close_editor", _, socket) do
    socket =
      socket
      |> assign(:show_editor, false)
      |> assign(:selected_scenario, nil)

    # Notify parent to update URL
    send(self(), {:scenarios_tab_navigate, :index})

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
        message =
          if selected_scenario && Map.has_key?(selected_scenario, :id),
            do: "Scenario updated",
            else: "Scenario created"

        send(self(), {:scenarios_tab_notify, :success, message})

        socket =
          socket
          |> assign(:show_editor, false)
          |> assign(:selected_scenario, nil)
          |> load_scenarios()

        # Notify parent to update URL
        send(self(), {:scenarios_tab_navigate, :index})

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to save scenario: #{inspect(error)}")
        send(self(), {:scenarios_tab_notify, :error, "Failed to save scenario"})
        {:noreply, socket}
    end
  end

  def handle_event("regenerate_webhook_token", _, socket) do
    selected_scenario = socket.assigns.selected_scenario

    # Generate new token
    new_token = generate_webhook_token()

    updated_scenario = Map.put(selected_scenario, :webhook_token, new_token)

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
    send(self(), {:scenarios_tab_notify, :success, "Webhook URL copied to clipboard"})
    {:noreply, socket}
  end

  def handle_event("new_scenario", _, socket) do
    send(self(), {:scenarios_tab_navigate, :new})
    {:noreply, socket}
  end

  def handle_event("edit_scenario", %{"scenario-id" => scenario_id}, socket) do
    send(self(), {:scenarios_tab_navigate, {:edit, scenario_id}})
    {:noreply, socket}
  end

  # Private functions

  defp load_scenarios(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    per_page = socket.assigns.per_page
    filter_enabled = socket.assigns.filter_enabled
    filter_scheduled = socket.assigns.filter_scheduled
    search_term = socket.assigns.search_term

    # Build base query with filters
    base_query =
      Scenario
      |> maybe_filter_by_enabled(filter_enabled)
      |> maybe_filter_by_scheduled(filter_scheduled)
      |> maybe_filter_by_search(search_term)

    # Get total count
    total_count =
      case Ash.count(base_query, actor: current_user, tenant: tenant_id) do
        {:ok, count} ->
          count

        {:error, error} ->
          Logger.error("Failed to count scenarios: #{inspect(error)}")
          0
      end

    total_pages = if total_count > 0, do: ceil(total_count / per_page), else: 1

    # The page can come from the URL, so it may point past the end after
    # scenarios were deleted or a link was shared; show the last page rather
    # than none.
    page = socket.assigns.current_page |> max(1) |> min(total_pages)
    offset = (page - 1) * per_page

    # Apply pagination. The id breaks ties between equal timestamps, so a
    # row cannot show on two pages or on none.
    paginated_query =
      base_query
      |> Ash.Query.sort(inserted_at: :desc, id: :desc)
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

    # Prune the expanded rows to this page, republish them to the URL and load
    # the detail those rows render. This must happen BEFORE the stream reset
    # below: a stream_insert after a reset appends, which would drop the
    # expanded rows to the bottom of the list.
    socket = sync_expanded_rows(socket, scenarios)

    socket
    |> stream(:scenarios, scenarios, reset: true)
    |> assign(:current_page, page)
    |> assign(:total_count, total_count)
    |> assign(:displayed_count, length(scenarios))
    |> assign(:total_pages, total_pages)
    |> notify_url_params()
  end

  # Keeps `expanded_rows` to the ids actually on the page and publishes the
  # pruned set, so the URL mirrors the visible table instead of accumulating ids
  # from earlier pages and filters. Also loads the executions and step tests the
  # expanded panel renders, which is what restores a row expanded from the URL.
  defp sync_expanded_rows(socket, scenarios) do
    by_id = Map.new(scenarios, &{to_string(&1.id), &1})
    expanded = ExpansionIds.resolve(socket.assigns.expanded_rows, Map.keys(by_id))

    notify_row_expansion(expanded)

    socket = assign(socket, :expanded_rows, expanded)

    Enum.reduce(expanded, socket, fn scenario_id, acc ->
      if Map.has_key?(acc.assigns.scenario_executions, scenario_id) do
        acc
      else
        acc
        |> load_scenario_executions(scenario_id)
        |> load_scenario_tests(Map.fetch!(by_id, scenario_id))
      end
    end)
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
    # Ensure scenario_id is a string for consistent map key usage
    scenario_id_str = to_string(scenario_id)

    Logger.debug("[ScenariosTab] Loading last 10 executions for scenario #{scenario_id_str}")

    try do
      executions =
        ScenarioExecution
        |> Ash.Query.filter(scenario_id == ^scenario_id_str)
        |> Ash.Query.sort(inserted_at: :desc)
        |> Ash.Query.limit(10)
        |> Ash.read!(actor: current_user, tenant: tenant_id)

      Logger.debug(
        "[ScenariosTab] Loaded #{length(executions)} executions for scenario #{scenario_id_str}"
      )

      scenario_executions =
        Map.put(socket.assigns.scenario_executions, scenario_id_str, executions)

      assign(socket, :scenario_executions, scenario_executions)
    rescue
      e ->
        Logger.error(
          "[ScenariosTab] Failed to load executions for scenario #{scenario_id_str}: #{inspect(e)}"
        )

        scenario_executions = Map.put(socket.assigns.scenario_executions, scenario_id_str, [])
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

  # Load tests referenced by scenario steps for display
  defp load_scenario_tests(socket, scenario) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    steps = scenario.steps || []

    # Single pass to extract unique non-nil test_ids using reduce + MapSet
    test_ids =
      Enum.reduce(steps, MapSet.new(), fn step, acc ->
        case step["test_id"] do
          nil -> acc
          test_id -> MapSet.put(acc, test_id)
        end
      end)
      |> MapSet.to_list()

    if test_ids == [] do
      socket
    else
      try do
        tests =
          Test
          |> Ash.Query.filter(id in ^test_ids)
          |> Ash.read!(actor: current_user, tenant: tenant_id)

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
          Logger.error("[ScenariosTab] Failed to load tests for scenario: #{inspect(e)}")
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

  def execution_result_color(:success), do: "text-blue-400"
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

  # Step editor helpers

  defp load_available_tests(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    try do
      Test
      |> Ash.Query.sort(name: :asc)
      |> Ash.read!(actor: current_user, tenant: tenant_id)
      |> Enum.map(fn test ->
        %{id: test.id, name: test.name, type: test.type, enabled: test.enabled}
      end)
    rescue
      error ->
        Logger.warning(
          "Failed to load available tests for tenant #{tenant_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp load_available_environments(socket) do
    # Skip the DB call entirely when the variables feature is off — environments
    # are part of the variables feature, and the UI hides the selector anyway.
    if AlterneraProxy.Licensing.feature_enabled?(:variables) do
      tenant_id = socket.assigns.tenant_id
      current_user = socket.assigns.current_user

      try do
        Environment
        |> Ash.Query.sort(name: :asc)
        |> Ash.read!(actor: current_user, tenant: tenant_id)
        |> Enum.map(fn env ->
          %{id: env.id, name: env.name}
        end)
      rescue
        error ->
          Logger.warning(
            "Failed to load available environments for tenant #{tenant_id}: #{inspect(error)}"
          )

          []
      end
    else
      []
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
  def format_relative_time(nil), do: "N/A"

  def format_relative_time(datetime) do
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
