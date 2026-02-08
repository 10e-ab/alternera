defmodule ReactiveProxyWeb.Tests.TestsListTab do
  @moduledoc """
  LiveComponent for managing tests (mocks, spies, probes).
  Extracted from TestsLive for tab-based architecture.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query
  alias ReactiveProxy.Testing.ProbeExecutor
  alias ReactiveProxy.Testing.Scenario
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution
  alias ReactiveProxy.Workers.TestStalenessChecker
  alias ReactiveProxyWeb.{JsonFormatter, XmlFormatter}

  @page_size 20

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:total_count, 0)
     |> assign(:displayed_count, 0)
     |> assign(:filters, %{"enabled" => "all", "priority" => "all", "name" => ""})
     |> assign(:filter_form, to_form(%{"enabled" => "all", "priority" => "all", "name" => ""}))
     |> assign(:active_filter_count, 0)
     |> assign(:filters_collapsed, false)
     |> assign(:expanded_rows, MapSet.new())
     |> assign(:expanded_sections, %{})
     |> assign(:test_executions, %{})
     |> assign(:current_page, 1)
     |> assign(:per_page, @page_size)
     |> assign(:total_pages, 0)
     |> assign(:show_diff_modal, false)
     |> assign(:diff_candidate, nil)
     |> assign(:diff_test, nil)
     |> assign(:skipped_headers, MapSet.new())
     |> assign(:sort_field, :priority)
     |> assign(:sort_direction, :asc)
     |> assign(:selected_execution, nil)
     |> assign(:running_probes, MapSet.new())
     |> assign(:show_add_to_scenario_modal, false)
     |> assign(:add_to_scenario_test, nil)
     |> assign(:available_scenarios, [])
     |> assign(:scenario_search, "")
     |> stream(:tests, [], reset: true)}
  end

  @impl true
  def update(assigns, socket) do
    # Handle row expand/collapse forwarded from parent LiveView
    cond do
      Map.has_key?(assigns, :expanded_row_id) && assigns[:action] == :expand ->
        {:ok, handle_row_expand(socket, assigns.expanded_row_id)}

      Map.has_key?(assigns, :collapsed_row_id) && assigns[:action] == :collapse ->
        {:ok, handle_row_collapse(socket, assigns.collapsed_row_id)}

      true ->
        # Continue with normal update processing
        do_update(assigns, socket)
    end
  end

  defp do_update(assigns, socket) do
    socket
    |> maybe_handle_staleness_check(assigns)
    |> maybe_handle_probe_complete(assigns)
    |> maybe_handle_probe_error(assigns)
    |> maybe_handle_test_execution(assigns)
    |> maybe_update_core_assigns(assigns)
    |> maybe_initialize_or_refresh(assigns)
    |> then(&{:ok, &1})
  end

  defp maybe_handle_staleness_check(socket, %{staleness_check_complete: data}),
    do: handle_staleness_check_complete(socket, data)

  defp maybe_handle_staleness_check(socket, _), do: socket

  defp maybe_handle_probe_complete(socket, %{probe_complete: data}),
    do: handle_probe_complete(socket, data)

  defp maybe_handle_probe_complete(socket, _), do: socket

  defp maybe_handle_probe_error(socket, %{probe_error: data}),
    do: handle_probe_error(socket, data)

  defp maybe_handle_probe_error(socket, _), do: socket

  defp maybe_handle_test_execution(socket, %{test_execution: data}),
    do: handle_test_execution(socket, data)

  defp maybe_handle_test_execution(socket, _), do: socket

  defp maybe_update_core_assigns(socket, %{tenant_id: tenant_id} = assigns) do
    socket
    |> assign(:id, assigns[:id])
    |> assign(:tenant_id, tenant_id)
    |> assign(:current_user, assigns.current_user)
    |> assign(:timezone, assigns[:timezone] || "UTC")
    |> assign(:test_type, assigns[:test_type] || :mock)
    |> assign(:url_params, assigns[:url_params] || %{})
    |> assign(:scenarios_enabled, assigns[:scenarios_enabled] || false)
  end

  defp maybe_update_core_assigns(socket, _), do: socket

  defp maybe_initialize_or_refresh(socket, assigns) do
    cond do
      not socket.assigns.initialized and Map.has_key?(assigns, :tenant_id) ->
        socket
        |> assign(:initialized, true)
        |> load_filters_from_url(assigns[:url_params] || %{})
        |> load_tests()

      Map.has_key?(assigns, :test_type) and socket.assigns[:test_type] != assigns[:test_type] ->
        socket
        |> assign(:test_type, assigns[:test_type])
        |> assign(:current_page, 1)
        |> load_tests()

      true ->
        socket
    end
  end

  defp handle_staleness_check_complete(socket, %{test_id: test_id, result: _result}) do
    # Just refresh the test data - parent LiveView handles the notification
    force_restream_test(socket, test_id)
  end

  defp handle_probe_complete(socket, %{test_id: test_id, execution: _execution}) do
    # Parent LiveView handles the notification
    running_probes = MapSet.delete(socket.assigns.running_probes, test_id)

    socket
    |> assign(:running_probes, running_probes)
    |> load_test_executions(test_id)
    |> force_restream_test(test_id)
  end

  defp handle_probe_error(socket, %{test_id: test_id, error: _error}) do
    # Parent LiveView handles the notification
    running_probes = MapSet.delete(socket.assigns.running_probes, test_id)
    assign(socket, :running_probes, running_probes)
  end

  defp handle_test_execution(socket, %{test_id: test_id, execution_result: _execution_result}) do
    # Reload executions if the row is expanded
    test_id_string = to_string(test_id)
    expanded_rows = socket.assigns.expanded_rows

    socket =
      if MapSet.member?(expanded_rows, test_id_string) do
        load_test_executions(socket, test_id_string)
      else
        socket
      end

    # Refresh the test in the stream to show updated last_execution_result
    force_restream_test(socket, test_id_string)
  end

  # Handle row expand forwarded from parent LiveView via send_update
  defp handle_row_expand(socket, test_id) do
    Logger.debug("[TestsListTab] handle_row_expand for test_id=#{test_id}")

    expanded_rows = MapSet.put(socket.assigns.expanded_rows, test_id)
    test_executions = socket.assigns.test_executions

    socket = assign(socket, :expanded_rows, expanded_rows)

    # Load executions if not already loaded
    if Map.has_key?(test_executions, test_id) do
      socket
    else
      socket
      |> load_test_executions(test_id)
      |> force_restream_test(test_id)
    end
  end

  # Handle row collapse forwarded from parent LiveView via send_update
  defp handle_row_collapse(socket, test_id) do
    Logger.debug("[TestsListTab] handle_row_collapse for test_id=#{test_id}")

    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, test_id)
    # Clean up test_executions to free memory when row is collapsed
    test_executions = Map.delete(socket.assigns.test_executions, test_id)

    socket
    |> assign(:expanded_rows, expanded_rows)
    |> assign(:test_executions, test_executions)
    |> force_restream_test(test_id)
  end

  defp load_filters_from_url(socket, params) do
    filters = %{
      "name" => params["tests_name"] || "",
      "enabled" => params["tests_enabled"] || "all",
      "priority" => params["tests_priority"] || "all"
    }

    filters_collapsed = params["tests_filters_collapsed"] == "true"
    active_filter_count = count_active_filters(filters)

    socket
    |> assign(:filters, filters)
    |> assign(:filter_form, to_form(filters))
    |> assign(:active_filter_count, active_filter_count)
    |> assign(:filters_collapsed, filters_collapsed)
  end

  # Event handlers

  @impl true
  def handle_event("update_filters", %{"filters" => filters}, socket) do
    active_filter_count = count_active_filters(filters)

    socket =
      socket
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:active_filter_count, active_filter_count)
      |> assign(:current_page, 1)
      |> load_tests()

    # Notify parent to update URL
    send(self(), {:tests_list_tab_filters_changed, filters})

    {:noreply, socket}
  end

  def handle_event("clear_filters", _params, socket) do
    initial_filters = %{
      "name" => "",
      "enabled" => "all",
      "priority" => "all"
    }

    socket =
      socket
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:active_filter_count, 0)
      |> assign(:current_page, 1)
      |> load_tests()

    send(self(), {:tests_list_tab_filters_changed, initial_filters})

    {:noreply, socket}
  end

  def handle_event("toggle_filters", _params, socket) do
    new_collapsed = !socket.assigns.filters_collapsed
    send(self(), {:tests_list_tab_filters_collapsed, new_collapsed})
    {:noreply, assign(socket, :filters_collapsed, new_collapsed)}
  end

  def handle_event("sort", %{"field" => field, "direction" => direction}, socket) do
    sort_field = parse_sort_field(field)
    sort_direction = parse_sort_direction(direction)

    socket =
      socket
      |> assign(:sort_field, sort_field)
      |> assign(:sort_direction, sort_direction)
      |> load_tests()

    {:noreply, socket}
  end

  def handle_event("run_probe", %{"test-id" => test_id}, socket) do
    running_tests = socket.assigns.running_probes

    if MapSet.member?(running_tests, test_id) do
      send(self(), {:tests_list_tab_notify, :warning, "Test is already running..."})
      {:noreply, socket}
    else
      current_user = socket.assigns.current_user
      tenant_id = socket.assigns.tenant_id
      liveview_pid = self()
      component_id = socket.assigns.id

      socket =
        socket
        |> assign(:running_probes, MapSet.put(running_tests, test_id))

      send(self(), {:tests_list_tab_notify, :info, "Running probe..."})

      Task.start(fn ->
        run_probe_task(test_id, tenant_id, current_user, liveview_pid, component_id)
      end)

      {:noreply, socket}
    end
  end

  def handle_event("toggle_enabled", %{"test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      fresh_test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)
      new_enabled = !fresh_test.enabled

      result =
        fresh_test
        |> Ash.Changeset.for_update(:update, %{enabled: new_enabled}, actor: current_user)
        |> Ash.update(tenant: tenant_id)

      case result do
        {:ok, updated_test} ->
          socket =
            socket
            |> force_restream_test(test_id)

          send(
            self(),
            {:tests_list_tab_notify, :success,
             "Test #{if(updated_test.enabled, do: "enabled", else: "disabled")}"}
          )

          {:noreply, socket}

        {:error, changeset} ->
          Logger.error("Failed to toggle test: #{inspect(changeset)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to toggle test"})
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Test not found with ID: #{test_id}")
        send(self(), {:tests_list_tab_notify, :error, "Test not found"})
        {:noreply, socket}

      e ->
        Logger.error("Exception in toggle_enabled: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "An error occurred while toggling the test"}
        )

        {:noreply, socket}
    end
  end

  def handle_event("delete_test", %{"test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

      case Ash.destroy(test, actor: current_user, tenant: tenant_id) do
        :ok ->
          socket = load_tests(socket)
          send(self(), {:tests_list_tab_notify, :success, "Test deleted"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete test: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to delete test"})
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Test not found with ID: #{test_id}")
        send(self(), {:tests_list_tab_notify, :error, "Test not found"})
        {:noreply, socket}

      e ->
        Logger.error("Exception in delete_test: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "An error occurred while deleting the test"}
        )

        {:noreply, socket}
    end
  end

  def handle_event("toggle_expand", %{"id" => test_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    test_executions = socket.assigns.test_executions

    is_expanding = not MapSet.member?(expanded_rows, test_id)

    updated_expanded =
      if is_expanding do
        MapSet.put(expanded_rows, test_id)
      else
        MapSet.delete(expanded_rows, test_id)
      end

    socket = assign(socket, :expanded_rows, updated_expanded)

    socket =
      if is_expanding do
        # Load executions and update_candidates when expanding
        socket =
          if Map.has_key?(test_executions, test_id) do
            socket
          else
            load_test_executions(socket, test_id)
          end

        # Force restream to load update_candidates for the pending updates section
        force_restream_test(socket, test_id)
      else
        # Clean up test_executions to free memory when collapsing
        socket
        |> assign(:test_executions, Map.delete(test_executions, test_id))
        |> force_restream_test(test_id)
      end

    {:noreply, socket}
  end

  def handle_event("client_expanded_row", %{"id" => test_id}, socket) do
    expanded_rows = MapSet.put(socket.assigns.expanded_rows, test_id)
    test_executions = socket.assigns.test_executions

    socket = assign(socket, :expanded_rows, expanded_rows)

    socket =
      if Map.has_key?(test_executions, test_id) do
        socket
      else
        socket = load_test_executions(socket, test_id)
        force_restream_test(socket, test_id)
      end

    {:noreply, socket}
  end

  def handle_event("client_collapsed_row", %{"id" => test_id}, socket) do
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, test_id)
    # Clean up test_executions to free memory when row is collapsed
    test_executions = Map.delete(socket.assigns.test_executions, test_id)

    socket =
      socket
      |> assign(:expanded_rows, expanded_rows)
      |> assign(:test_executions, test_executions)
      |> force_restream_test(test_id)

    {:noreply, socket}
  end

  def handle_event("client_collapsed_rule", %{"id" => test_id}, socket) do
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, test_id)
    # Clean up test_executions to free memory when row is collapsed
    test_executions = Map.delete(socket.assigns.test_executions, test_id)

    socket =
      socket
      |> assign(:expanded_rows, expanded_rows)
      |> assign(:test_executions, test_executions)
      |> force_restream_test(test_id)

    {:noreply, socket}
  end

  def handle_event("toggle_section", %{"test-id" => test_id, "section" => section}, socket) do
    expanded_sections = socket.assigns.expanded_sections
    test_sections = Map.get(expanded_sections, test_id, %{})
    is_expanded = Map.get(test_sections, section, false)

    updated_test_sections = Map.put(test_sections, section, !is_expanded)
    updated_expanded_sections = Map.put(expanded_sections, test_id, updated_test_sections)

    socket = assign(socket, :expanded_sections, updated_expanded_sections)
    socket = force_restream_test(socket, test_id)

    {:noreply, socket}
  end

  def handle_event("refresh_executions", %{"test-id" => test_id}, socket) do
    socket = load_test_executions(socket, test_id)
    socket = force_restream_test(socket, test_id)
    {:noreply, socket}
  end

  def handle_event("show_execution_details", %{"execution-id" => execution_id}, socket) do
    execution =
      socket.assigns.test_executions
      |> Map.values()
      |> List.flatten()
      |> Enum.find(&(&1.id == execution_id))

    if execution do
      {:noreply, assign(socket, :selected_execution, execution)}
    else
      Logger.warning("[TestsListTab] Execution not found: #{execution_id}")
      {:noreply, socket}
    end
  end

  def handle_event("close_execution_details", _params, socket) do
    {:noreply, assign(socket, :selected_execution, nil)}
  end

  def handle_event("check_staleness", %{"test-id" => test_id}, socket) do
    tenant_id = socket.assigns.tenant_id
    liveview_pid = self()
    component_id = socket.assigns.id

    # Start async staleness check
    Task.start(fn ->
      fake_job = %Oban.Job{
        args: %{"tenant_id" => tenant_id, "test_id" => test_id},
        worker: "ReactiveProxy.Workers.TestStalenessChecker"
      }

      case TestStalenessChecker.perform(fake_job) do
        {:ok, result} ->
          Logger.info("[TestsListTab] Staleness check completed: #{inspect(result)}")

          send(
            liveview_pid,
            {:tests_list_staleness_check_complete, component_id, test_id, result}
          )

        {:error, error} ->
          Logger.error("[TestsListTab] Staleness check failed: #{inspect(error)}")

          send(
            liveview_pid,
            {:tests_list_staleness_check_complete, component_id, test_id,
             %{error: true, message: inspect(error)}}
          )
      end
    end)

    # Send immediate feedback to user
    send(liveview_pid, {:tests_list_tab_notify, :info, "Checking for updates..."})

    {:noreply, socket}
  end

  def handle_event("view_diff", %{"candidate-id" => candidate_id, "test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    alias ReactiveProxy.Proxy.HttpExchange
    alias ReactiveProxy.Testing.TestUpdateCandidate

    try do
      candidate =
        Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

      candidate =
        if candidate.status_code_changed do
          case Ash.get(HttpExchange, candidate.exchange_id,
                 tenant: tenant_id,
                 actor: current_user
               ) do
            {:ok, exchange} ->
              candidate
              |> Map.put(:status_code_old, test.status_code)
              |> Map.put(:status_code_new, exchange.status_code)

            {:error, error} ->
              Logger.warning(
                "[TestsListTab] Exchange not found for diff #{candidate.exchange_id}: #{inspect(error)}"
              )

              candidate
              |> Map.put(:status_code_old, test.status_code)
              |> Map.put(:status_code_new, nil)
          end
        else
          candidate
        end

      socket =
        socket
        |> assign(:show_diff_modal, true)
        |> assign(:diff_candidate, candidate)
        |> assign(:diff_test, test)
        |> assign(:skipped_headers, MapSet.new())

      {:noreply, socket}
    rescue
      error ->
        Logger.error("Failed to load diff data: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to load diff data"})
        {:noreply, socket}
    end
  end

  def handle_event("close_diff_modal", _, socket) do
    socket =
      socket
      |> assign(:show_diff_modal, false)
      |> assign(:diff_candidate, nil)
      |> assign(:diff_test, nil)
      |> assign(:skipped_headers, MapSet.new())

    {:noreply, socket}
  end

  def handle_event("skip_header", %{"header-name" => header_name}, socket) do
    skipped = MapSet.put(socket.assigns.skipped_headers, header_name)
    {:noreply, assign(socket, :skipped_headers, skipped)}
  end

  def handle_event("unskip_header", %{"header-name" => header_name}, socket) do
    skipped = MapSet.delete(socket.assigns.skipped_headers, header_name)
    {:noreply, assign(socket, :skipped_headers, skipped)}
  end

  def handle_event(
        "apply_update",
        %{"candidate-id" => candidate_id, "test-id" => test_id},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      alias ReactiveProxy.Testing.TestUpdateCandidate

      candidate =
        Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

      exchange =
        Ash.get!(ReactiveProxy.Proxy.HttpExchange, candidate.exchange_id,
          actor: current_user,
          tenant: tenant_id
        )

      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

      update_params = %{
        status_code: exchange.status_code,
        response_headers: exchange.response_headers,
        response_text_body: exchange.response_text_body,
        response_binary_body: exchange.response_binary_body,
        response_content_type: exchange.response_content_type,
        response_body_size: exchange.response_body_size,
        last_updated_from_exchange_id: exchange.id
      }

      case Test.update(test, update_params, actor: current_user, tenant: tenant_id) do
        {:ok, _updated_test} ->
          TestUpdateCandidate.apply_update(candidate, actor: current_user, tenant: tenant_id)
          update_test_update_available_flag(test_id, current_user, tenant_id)

          socket =
            socket
            |> assign(:show_diff_modal, false)
            |> assign(:diff_candidate, nil)
            |> assign(:diff_test, nil)
            |> load_tests()

          send(
            self(),
            {:tests_list_tab_notify, :success, "Test updated successfully from exchange"}
          )

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to apply update: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to apply update"})
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in apply_update: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "An error occurred while applying the update"}
        )

        {:noreply, socket}
    end
  end

  def handle_event(
        "dismiss_update",
        %{"candidate-id" => candidate_id, "test-id" => test_id},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      alias ReactiveProxy.Testing.TestUpdateCandidate

      candidate =
        Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

      case TestUpdateCandidate.dismiss_update(
             candidate,
             %{dismissed_reason: "User dismissed"},
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, _dismissed_candidate} ->
          update_test_update_available_flag(test_id, current_user, tenant_id)

          socket =
            socket
            |> assign(:show_diff_modal, false)
            |> assign(:diff_candidate, nil)
            |> assign(:diff_test, nil)
            |> load_tests()

          send(self(), {:tests_list_tab_notify, :success, "Update dismissed"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to dismiss update: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to dismiss update"})
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in dismiss_update: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "An error occurred while dismissing the update"}
        )

        {:noreply, socket}
    end
  end

  def handle_event(
        "apply_body_only",
        %{"candidate-id" => candidate_id, "test-id" => test_id},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      alias ReactiveProxy.Testing.TestUpdateCandidate

      candidate =
        Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

      exchange =
        Ash.get!(ReactiveProxy.Proxy.HttpExchange, candidate.exchange_id,
          actor: current_user,
          tenant: tenant_id
        )

      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

      update_params = %{
        response_text_body: exchange.response_text_body,
        response_binary_body: exchange.response_binary_body,
        response_content_type: exchange.response_content_type,
        response_body_size: exchange.response_body_size,
        last_updated_from_exchange_id: exchange.id
      }

      case Test.update(test, update_params, actor: current_user, tenant: tenant_id) do
        {:ok, _updated_test} ->
          TestUpdateCandidate.apply_update(candidate, actor: current_user, tenant: tenant_id)
          update_test_update_available_flag(test_id, current_user, tenant_id)

          socket =
            socket
            |> assign(:show_diff_modal, false)
            |> assign(:diff_candidate, nil)
            |> assign(:diff_test, nil)
            |> load_tests()

          send(self(), {:tests_list_tab_notify, :success, "Response body updated successfully"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to apply body update: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to apply body update"})
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in apply_body_only: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "An error occurred while applying body update"}
        )

        {:noreply, socket}
    end
  end

  def handle_event(
        "apply_headers_only",
        %{"candidate-id" => candidate_id, "test-id" => test_id},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    skipped_headers = socket.assigns.skipped_headers

    try do
      do_apply_headers_only(
        socket,
        candidate_id,
        test_id,
        current_user,
        tenant_id,
        skipped_headers
      )
    rescue
      e ->
        Logger.error("Exception in apply_headers_only: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "An error occurred while applying headers update"}
        )

        {:noreply, socket}
    end
  end

  def handle_event("ignore_header_diff", %{"test-id" => test_id} = params, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    ignore_type = Map.get(params, "ignore-type", "all")

    try do
      alias ReactiveProxy.Testing.IgnoreRuleMatcher

      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

      {rule, success_message} =
        case ignore_type do
          "value_changes" ->
            {%{"ignore_value_changes" => true},
             "Header value changes will be ignored in future diff checks"}

          _ ->
            {%{"ignore_all" => true}, "All header changes will be ignored in future diff checks"}
        end

      updated_rules = IgnoreRuleMatcher.add_ignore_rule(test, "headers", rule)

      case Test.update(test, %{ignored_diff_patterns: updated_rules},
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, updated_test} ->
          socket = assign(socket, :diff_test, updated_test)
          send(self(), {:tests_list_tab_notify, :success, success_message})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to add header ignore rule: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to add ignore rule"})
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in ignore_header_diff: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "An error occurred while adding ignore rule"}
        )

        {:noreply, socket}
    end
  end

  def handle_event(
        "apply_status_code",
        %{"test-id" => test_id, "status-code" => status_code_str},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)
      status_code = String.to_integer(status_code_str)

      case Test.update(test, %{status_code: status_code}, actor: current_user, tenant: tenant_id) do
        {:ok, updated_test} ->
          socket = assign(socket, :diff_test, updated_test)

          send(
            self(),
            {:tests_list_tab_notify, :success, "Status code updated to #{status_code}"}
          )

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to apply status code: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to apply status code"})
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in apply_status_code: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "An error occurred while applying status code"}
        )

        {:noreply, socket}
    end
  end

  def handle_event("ignore_status_code_diff", %{"test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      alias ReactiveProxy.Testing.IgnoreRuleMatcher

      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)
      rule = %{"ignore_changes" => true}
      updated_rules = IgnoreRuleMatcher.add_ignore_rule(test, "status_code", rule)

      case Test.update(test, %{ignored_diff_patterns: updated_rules},
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, _updated_test} ->
          send(
            self(),
            {:tests_list_tab_notify, :success,
             "Status code changes will be ignored in future diff checks"}
          )

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to add status code ignore rule: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to add ignore rule"})
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in ignore_status_code_diff: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "An error occurred while adding ignore rule"}
        )

        {:noreply, socket}
    end
  end

  def handle_event(
        "add_allowed_status_codes",
        %{"test-id" => test_id, "codes" => codes_json},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      alias ReactiveProxy.Testing.IgnoreRuleMatcher

      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)
      codes = Jason.decode!(codes_json)

      current_rules = test.ignored_diff_patterns || %{}
      status_rules = Map.get(current_rules, "status_code", %{})
      current_allowed = Map.get(status_rules, "allowed_status_codes", [])
      new_allowed = Enum.uniq(current_allowed ++ codes)

      rule = %{"set_allowed_status_codes" => new_allowed}
      updated_rules = IgnoreRuleMatcher.add_ignore_rule(test, "status_code", rule)

      case Test.update(test, %{ignored_diff_patterns: updated_rules},
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, updated_test} ->
          codes_str = Enum.join(codes, ", ")
          socket = assign(socket, :diff_test, updated_test)

          send(
            self(),
            {:tests_list_tab_notify, :success, "Status codes #{codes_str} added to allowed list"}
          )

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to add allowed status codes: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to add allowed status codes"})
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in add_allowed_status_codes: #{inspect(e)}")

        send(
          self(),
          {:tests_list_tab_notify, :error, "An error occurred while adding allowed status codes"}
        )

        {:noreply, socket}
    end
  end

  def handle_event("new_test", _params, socket) do
    send(self(), {:tests_list_tab_navigate, :new, socket.assigns.test_type})
    {:noreply, socket}
  end

  def handle_event("edit_test", %{"test-id" => test_id}, socket) do
    send(self(), {:tests_list_tab_navigate, {:edit, test_id}})
    {:noreply, socket}
  end

  def handle_event("show_add_to_scenario", %{"test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)
      scenarios = load_available_scenarios(socket)

      socket =
        socket
        |> assign(:show_add_to_scenario_modal, true)
        |> assign(:add_to_scenario_test, test)
        |> assign(:available_scenarios, scenarios)
        |> assign(:scenario_search, "")

      {:noreply, socket}
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Test not found with ID: #{test_id}")
        send(self(), {:tests_list_tab_notify, :error, "Test not found"})
        {:noreply, socket}

      e ->
        Logger.error("Exception in show_add_to_scenario: #{inspect(e)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to load scenarios"})
        {:noreply, socket}
    end
  end

  def handle_event("close_add_to_scenario", _params, socket) do
    socket =
      socket
      |> assign(:show_add_to_scenario_modal, false)
      |> assign(:add_to_scenario_test, nil)
      |> assign(:available_scenarios, [])
      |> assign(:scenario_search, "")

    {:noreply, socket}
  end

  def handle_event("search_scenarios", %{"scenario_search" => search}, socket) do
    {:noreply, assign(socket, :scenario_search, search)}
  end

  def handle_event(
        "add_test_to_scenario",
        %{"scenario-id" => scenario_id, "step-type" => step_type},
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    test = socket.assigns.add_to_scenario_test

    try do
      scenario = Ash.get!(Scenario, scenario_id, actor: current_user, tenant: tenant_id)

      # Get existing steps or empty list
      existing_steps = scenario.steps || []

      # Create new step at the end
      new_order = length(existing_steps) + 1

      new_step = %{
        "order" => new_order,
        "step_type" => step_type,
        "test_id" => test.id,
        "name" => test.name || "",
        "continue_on_failure" => false,
        "config" => %{}
      }

      updated_steps = existing_steps ++ [new_step]

      case Ash.update(scenario, %{steps: updated_steps},
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, _updated_scenario} ->
          socket =
            socket
            |> assign(:show_add_to_scenario_modal, false)
            |> assign(:add_to_scenario_test, nil)
            |> assign(:available_scenarios, [])

          send(
            self(),
            {:tests_list_tab_notify, :success, "Test added to scenario \"#{scenario.name}\""}
          )

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to add test to scenario: #{inspect(error)}")
          send(self(), {:tests_list_tab_notify, :error, "Failed to add test to scenario"})
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Scenario not found with ID: #{scenario_id}")
        send(self(), {:tests_list_tab_notify, :error, "Scenario not found"})
        {:noreply, socket}

      e ->
        Logger.error("Exception in add_test_to_scenario: #{inspect(e)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to add test to scenario"})
        {:noreply, socket}
    end
  end

  def handle_event("stop_propagation", _params, socket) do
    {:noreply, socket}
  end

  # Private functions

  defp do_apply_headers_only(
         socket,
         candidate_id,
         test_id,
         current_user,
         tenant_id,
         skipped_headers
       ) do
    alias ReactiveProxy.Testing.TestUpdateCandidate

    candidate =
      Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

    exchange =
      Ash.get!(ReactiveProxy.Proxy.HttpExchange, candidate.exchange_id,
        actor: current_user,
        tenant: tenant_id
      )

    test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

    new_headers = build_new_headers(test, exchange, candidate, skipped_headers)
    update_params = %{response_headers: new_headers, last_updated_from_exchange_id: exchange.id}

    case Test.update(test, update_params, actor: current_user, tenant: tenant_id) do
      {:ok, _updated_test} ->
        TestUpdateCandidate.apply_update(candidate, actor: current_user, tenant: tenant_id)
        update_test_update_available_flag(test_id, current_user, tenant_id)
        message = build_headers_update_message(skipped_headers)

        socket =
          socket
          |> assign(:show_diff_modal, false)
          |> assign(:diff_candidate, nil)
          |> assign(:diff_test, nil)
          |> assign(:skipped_headers, MapSet.new())
          |> load_tests()

        send(self(), {:tests_list_tab_notify, :success, message})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to apply headers update: #{inspect(error)}")
        send(self(), {:tests_list_tab_notify, :error, "Failed to apply headers update"})
        {:noreply, socket}
    end
  end

  defp build_new_headers(_test, exchange, _candidate, skipped_headers)
       when map_size(skipped_headers.map) == 0 do
    exchange.response_headers
  end

  defp build_new_headers(test, _exchange, candidate, skipped_headers) do
    current_headers = test.response_headers || %{}
    headers_diff = candidate.headers_diff || %{}

    Enum.reduce(headers_diff, current_headers, fn {header_name, change}, acc ->
      if MapSet.member?(skipped_headers, header_name) do
        acc
      else
        apply_header_change(acc, header_name, change)
      end
    end)
  end

  defp apply_header_change(headers, header_name, change) do
    change_type = Map.get(change, "change") || Map.get(change, :change)

    case change_type do
      "added" ->
        value = Map.get(change, "value") || Map.get(change, :value)
        Map.put(headers, header_name, value)

      "changed" ->
        value = Map.get(change, "new") || Map.get(change, :new)
        Map.put(headers, header_name, value)

      "removed" ->
        Map.delete(headers, header_name)

      _ ->
        headers
    end
  end

  defp build_headers_update_message(skipped_headers) do
    skipped_count = MapSet.size(skipped_headers)

    if skipped_count > 0 do
      "Response headers updated (#{skipped_count} skipped)"
    else
      "Response headers updated successfully"
    end
  end

  defp run_probe_task(test_id, tenant_id, current_user, liveview_pid, component_id) do
    case Ash.get(Test, test_id, actor: current_user, tenant: tenant_id) do
      {:ok, test} ->
        case ProbeExecutor.execute(test, tenant_id, triggered_by: :manual, actor: current_user) do
          {:ok, execution} ->
            send(liveview_pid, {:tests_list_probe_complete, component_id, test_id, execution})

          {:error, error} ->
            send(liveview_pid, {:tests_list_probe_error, component_id, test_id, error})
        end

      {:error, error} ->
        Logger.warning(
          "[TestsListTab] Failed to load test for probe #{test_id}: #{inspect(error)}"
        )

        send(liveview_pid, {:tests_list_probe_error, component_id, test_id, :not_found})
    end
  end

  defp force_restream_test(socket, test_id) do
    # Guard against the case where the stream isn't initialized yet
    # (e.g., component was just created via send_update after async task completed)
    unless Map.has_key?(socket.assigns, :streams) do
      socket
    else
      tenant_id = socket.assigns.tenant_id
      current_user = socket.assigns.current_user

      case Test
           |> Ash.Query.for_read(:read, %{}, tenant: tenant_id)
           |> Ash.Query.filter(id == ^test_id)
           |> Ash.Query.load([:match_count, :update_candidates, :last_execution_result])
           |> Ash.Query.select([
             :id,
             :name,
             :description,
             :type,
             :enabled,
             :priority,
             :update_available,
             :last_staleness_check_at,
             :inserted_at,
             :updated_at,
             :conditions,
             :assertions,
             :status_code,
             :response_delay_ms,
             :ignored_diff_patterns
           ])
           |> Ash.read_one(actor: current_user, tenant: tenant_id) do
        {:ok, test} when not is_nil(test) ->
          stream_insert(socket, :tests, test)

        _ ->
          socket
      end
    end
  end

  defp update_test_update_available_flag(test_id, current_user, tenant_id) do
    import Ecto.Query

    has_pending =
      ReactiveProxy.Repo.exists?(
        from(c in ReactiveProxy.Testing.TestUpdateCandidate,
          where:
            c.test_id == ^test_id and
              c.tenant_id == ^tenant_id and
              is_nil(c.applied_at) and
              is_nil(c.dismissed_at)
        )
      )

    case Ash.get(Test, test_id, actor: current_user, tenant: tenant_id) do
      {:ok, test} ->
        Test.update(test, %{update_available: has_pending},
          actor: current_user,
          tenant: tenant_id
        )

      {:error, error} ->
        Logger.error("Failed to get test #{test_id} for flag update: #{inspect(error)}")
        {:error, error}
    end
  end

  defp load_tests(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    filters = socket.assigns.filters
    page = socket.assigns.current_page
    per_page = socket.assigns.per_page
    sort_field = socket.assigns.sort_field
    sort_direction = socket.assigns.sort_direction
    test_type = socket.assigns.test_type
    offset = (page - 1) * per_page

    base_query =
      Test
      |> apply_query_filters(filters)
      |> Ash.Query.filter(type == ^test_type)

    total_count =
      case Ash.count(base_query, actor: current_user, tenant: tenant_id) do
        {:ok, count} -> count
        _ -> 0
      end

    paginated_query =
      base_query
      |> Ash.Query.sort([{sort_field, sort_direction}])
      |> Ash.Query.offset(offset)
      |> Ash.Query.limit(per_page)
      # Note: Removed :update_candidates from load - it contains large response_diff data
      # The update_available flag is sufficient for the list view badge
      # update_candidates are loaded on-demand when row is expanded via force_restream_test
      |> Ash.Query.load([:match_count, :last_execution_result])
      |> Ash.Query.select([
        :id,
        :name,
        :description,
        :type,
        :enabled,
        :priority,
        :update_available,
        :last_staleness_check_at,
        :inserted_at,
        :updated_at,
        :conditions,
        :assertions,
        :status_code,
        :response_delay_ms,
        :ignored_diff_patterns,
        :query_params
      ])

    tests =
      case Ash.read(paginated_query, actor: current_user, tenant: tenant_id) do
        {:ok, results} ->
          results

        {:error, error} ->
          Logger.error("Failed to load tests: #{inspect(error)}")
          []
      end

    total_pages = if total_count > 0, do: ceil(total_count / per_page), else: 1

    socket
    |> stream(:tests, tests, reset: true)
    |> assign(:total_count, total_count)
    |> assign(:displayed_count, length(tests))
    |> assign(:total_pages, total_pages)
  end

  defp apply_query_filters(query, filters) do
    query
    |> maybe_filter_by_name(filters["name"])
    |> maybe_filter_by_enabled(filters["enabled"])
    |> maybe_filter_by_priority(filters["priority"])
  end

  defp maybe_filter_by_name(query, nil), do: query
  defp maybe_filter_by_name(query, ""), do: query

  defp maybe_filter_by_name(query, name) do
    search_term = "%#{name}%"
    Ash.Query.filter(query, ilike(name, ^search_term) or ilike(description, ^search_term))
  end

  defp maybe_filter_by_enabled(query, "all"), do: query
  defp maybe_filter_by_enabled(query, nil), do: query
  defp maybe_filter_by_enabled(query, "enabled"), do: Ash.Query.filter(query, enabled == true)
  defp maybe_filter_by_enabled(query, "disabled"), do: Ash.Query.filter(query, enabled == false)
  defp maybe_filter_by_enabled(query, _), do: query

  defp maybe_filter_by_priority(query, "all"), do: query
  defp maybe_filter_by_priority(query, nil), do: query
  defp maybe_filter_by_priority(query, "high"), do: Ash.Query.filter(query, priority <= 50)

  defp maybe_filter_by_priority(query, "normal"),
    do: Ash.Query.filter(query, priority > 50 and priority <= 150)

  defp maybe_filter_by_priority(query, "low"), do: Ash.Query.filter(query, priority > 150)
  defp maybe_filter_by_priority(query, _), do: query

  defp count_active_filters(filters) do
    Enum.count(filters, fn {key, value} ->
      key not in ["row_limit"] and value not in [nil, "", "all", []]
    end)
  end

  defp load_test_executions(socket, test_id) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    try do
      # Only select fields needed for display to minimize memory usage
      # The UI only needs: id, execution_result, triggered_by, inserted_at, failure_reason
      executions =
        TestExecution
        |> Ash.Query.for_read(:read, %{},
          actor: current_user,
          tenant: tenant_id
        )
        |> Ash.Query.filter(test_id == ^test_id)
        |> Ash.Query.sort(inserted_at: :desc)
        |> Ash.Query.limit(10)
        |> Ash.Query.select([
          :id,
          :execution_result,
          :triggered_by,
          :inserted_at,
          :failure_reason
        ])
        |> Ash.read!()

      test_executions = Map.put(socket.assigns.test_executions, test_id, executions)
      assign(socket, :test_executions, test_executions)
    rescue
      e ->
        Logger.error(
          "[TestsListTab] Failed to load executions for test #{test_id}: #{inspect(e)}"
        )

        test_executions = Map.put(socket.assigns.test_executions, test_id, [])
        assign(socket, :test_executions, test_executions)
    end
  end

  @sort_fields ~w(name priority type enabled match_count inserted_at)a

  defp parse_sort_field(nil), do: :priority
  defp parse_sort_field(""), do: :priority

  defp parse_sort_field(field) when is_binary(field) do
    field_atom = String.to_existing_atom(field)
    if field_atom in @sort_fields, do: field_atom, else: :priority
  rescue
    ArgumentError -> :priority
  end

  defp parse_sort_direction(nil), do: :asc
  defp parse_sort_direction("asc"), do: :asc
  defp parse_sort_direction("desc"), do: :desc
  defp parse_sort_direction(_), do: :asc

  defp load_available_scenarios(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    try do
      Scenario
      |> Ash.Query.sort(name: :asc)
      |> Ash.read!(actor: current_user, tenant: tenant_id)
      |> Enum.map(fn scenario ->
        %{
          id: scenario.id,
          name: scenario.name,
          enabled: scenario.enabled,
          step_count: length(scenario.steps || [])
        }
      end)
    rescue
      e ->
        Logger.error("Failed to load scenarios: #{inspect(e)}")
        []
    end
  end

  # Helper functions for templates

  def format_condition(condition) when is_map(condition) do
    format_condition_by_type(condition["type"], condition)
  end

  def format_condition(_), do: "Invalid condition"

  defp format_condition_by_type("header", c),
    do: "Header: #{c["field"]} #{c["operator"]} #{c["value"]}"

  defp format_condition_by_type("path", c),
    do: "Path #{c["operator"] || "matches"} #{c["pattern"]}"

  defp format_condition_by_type("method", c), do: "Method = #{c["value"]}"
  defp format_condition_by_type("protocol", c), do: "Protocol = #{c["value"]}"

  defp format_condition_by_type("query", c),
    do: "Query: #{c["field"]} #{c["operator"]} #{c["value"]}"

  defp format_condition_by_type("port", c), do: "Port #{c["operator"] || "="} #{c["value"]}"

  defp format_condition_by_type(type, c),
    do: "#{type || "unknown"}: #{c["value"] || c["pattern"] || ""}"

  @doc """
  Transforms conditions map into a key-value format suitable for details_kv_list.
  Groups multiple conditions of the same type into lists.
  """
  def conditions_to_kv_list(nil), do: %{}
  def conditions_to_kv_list(conditions) when map_size(conditions) == 0, do: %{}

  def conditions_to_kv_list(conditions) when is_map(conditions) do
    conditions
    |> Enum.map(fn {_key, condition} ->
      {condition_type_label(condition["type"]), format_condition_value(condition)}
    end)
    |> Enum.group_by(fn {type, _value} -> type end, fn {_type, value} -> value end)
    |> Enum.map(fn {type, values} ->
      case values do
        [single] -> {type, single}
        multiple -> {type, multiple}
      end
    end)
    |> Enum.into(%{})
  end

  defp condition_type_label("header"), do: "Header"
  defp condition_type_label("path"), do: "Path"
  defp condition_type_label("method"), do: "Method"
  defp condition_type_label("protocol"), do: "Protocol"
  defp condition_type_label("query"), do: "Query"
  defp condition_type_label("port"), do: "Port"
  defp condition_type_label(type), do: String.capitalize(type || "Unknown")

  defp format_condition_value(%{"type" => "header"} = c),
    do: "#{c["field"]} #{c["operator"]} #{c["value"]}"

  defp format_condition_value(%{"type" => "path"} = c),
    do: "#{c["operator"] || "matches"} #{c["pattern"]}"

  defp format_condition_value(%{"type" => "method"} = c), do: "= #{c["value"]}"
  defp format_condition_value(%{"type" => "protocol"} = c), do: "= #{c["value"]}"

  defp format_condition_value(%{"type" => "query"} = c),
    do: "#{c["field"]} #{c["operator"]} #{c["value"]}"

  defp format_condition_value(%{"type" => "port"} = c),
    do: "#{c["operator"] || "="} #{c["value"]}"

  defp format_condition_value(c), do: c["value"] || c["pattern"] || ""

  def format_match_type(:header), do: "Header Match"
  def format_match_type(:conditions), do: "Conditions Match"
  def format_match_type(_), do: "Unknown"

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

  def get_content_type(nil), do: nil

  def get_content_type(headers) when is_map(headers) do
    headers
    |> Enum.find(fn {k, _v} -> String.downcase(to_string(k)) == "content-type" end)
    |> case do
      {_, v} -> v
      nil -> nil
    end
  end

  def get_content_type(_), do: nil

  def format_assertion_value(assertion) do
    type = assertion["type"]
    format_assertion_by_type(type, assertion)
  end

  defp format_assertion_by_type("status_code", assertion) do
    operator = assertion["operator"] || "equals"
    "#{operator} #{assertion["value"]}"
  end

  defp format_assertion_by_type("response_time", assertion) do
    operator = assertion["operator"] || "less_than"
    "#{operator} #{assertion["value"]}ms"
  end

  defp format_assertion_by_type("response_header", assertion) do
    header = assertion["header_name"] || "unknown"
    operator = assertion["operator"] || "equals"
    "#{header} #{operator} #{assertion["value"]}"
  end

  defp format_assertion_by_type("response_body", assertion), do: format_body_assertion(assertion)
  defp format_assertion_by_type("request_body", assertion), do: format_body_assertion(assertion)

  defp format_assertion_by_type(_, assertion),
    do: assertion["value"] || assertion["expected"] || ""

  defp format_body_assertion(assertion) do
    operator = assertion["operator"] || "contains"
    value = assertion["value"] || ""
    value_str = if is_binary(value), do: value, else: inspect(value)
    truncated = truncate_value(value_str, 100)
    "#{operator} #{truncated}"
  end

  defp truncate_value(str, max_len) when byte_size(str) > max_len do
    String.slice(str, 0, max_len) <> "..."
  end

  defp truncate_value(str, _max_len), do: str

  # Colorized diff component
  attr :diff, :string, required: true
  attr :class, :string, default: ""

  def colorized_diff(assigns) do
    lines =
      (assigns.diff || "")
      |> String.split("\n")
      |> Enum.map(fn line ->
        cond do
          String.starts_with?(line, "+ ") -> {:added, line}
          String.starts_with?(line, "- ") -> {:removed, line}
          true -> {:unchanged, line}
        end
      end)

    assigns = assign(assigns, :lines, lines)

    ~H"""
    <pre class={["p-4 text-xs font-mono overflow-x-auto whitespace-pre", @class]}><code><%= for {type, line} <- @lines do %><span class={line_class(type)}>{line}
    </span><% end %></code></pre>
    """
  end

  defp line_class(:added), do: "text-green-400"
  defp line_class(:removed), do: "text-red-400"
  defp line_class(_), do: "text-gray-400"

  # Helper functions for "Add to Scenario" feature

  def filter_scenarios(scenarios, ""), do: scenarios
  def filter_scenarios(scenarios, nil), do: scenarios

  def filter_scenarios(scenarios, search) do
    search_lower = String.downcase(search)

    Enum.filter(scenarios, fn scenario ->
      String.contains?(String.downcase(scenario.name || ""), search_lower)
    end)
  end

  def default_step_type_for_test(:mock), do: "enable_mock"
  def default_step_type_for_test(:spy), do: "verify_spy"
  def default_step_type_for_test(:probe), do: "run_request"
  def default_step_type_for_test(_), do: "enable_mock"

  def format_step_type("enable_mock"), do: "Enable Mock"
  def format_step_type("disable_mock"), do: "Disable Mock"
  def format_step_type("run_request"), do: "Run Request"
  def format_step_type("verify_mock"), do: "Verify Mock"
  def format_step_type("verify_spy"), do: "Verify Spy"
  def format_step_type("wait_ms"), do: "Wait"
  def format_step_type(type), do: type

  def step_type_badge_class("enable_mock"),
    do: "bg-green-100 text-green-800 dark:bg-green-900/30 dark:text-green-400"

  def step_type_badge_class("disable_mock"),
    do: "bg-yellow-100 text-yellow-800 dark:bg-yellow-900/30 dark:text-yellow-400"

  def step_type_badge_class("run_request"),
    do: "bg-blue-100 text-blue-800 dark:bg-blue-900/30 dark:text-blue-400"

  def step_type_badge_class("verify_mock"),
    do: "bg-purple-100 text-purple-800 dark:bg-purple-900/30 dark:text-purple-400"

  def step_type_badge_class("verify_spy"),
    do: "bg-cyan-100 text-cyan-800 dark:bg-cyan-900/30 dark:text-cyan-400"

  def step_type_badge_class("wait_ms"),
    do: "bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-400"

  def step_type_badge_class(_),
    do: "bg-gray-100 text-gray-800 dark:bg-gray-700 dark:text-gray-400"
end
