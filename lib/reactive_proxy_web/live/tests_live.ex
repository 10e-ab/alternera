defmodule ReactiveProxyWeb.TestsLive do
  @moduledoc """
  LiveView for managing tests (mocks and assertions).
  """

  use ReactiveProxyWeb, :live_view
  require Logger
  require Ash.Query
  import ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxy.Testing.ProbeExecutor
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution
  alias ReactiveProxy.Workers.TestStalenessChecker
  alias ReactiveProxyWeb.{JsonFormatter, XmlFormatter}
  alias ReactiveProxyWeb.Tests.ScenariosTab
  alias ReactiveProxyWeb.Tests.TestsListTab

  @page_size 20
  @tabs [
    %{id: "mocks", label: "Mocks", filter: :mock},
    %{id: "spies", label: "Spies", filter: :spy},
    %{id: "probes", label: "Probes", filter: :probe},
    %{id: "scenarios", label: "Scenarios", filter: :scenario}
  ]

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    Logger.info("[Tests] Mounting TestsLive")

    # Get tenant from current user
    current_user = socket.assigns[:current_user]
    tenant_id = current_user.current_tenant_id

    # Subscribe to staleness check results if connected
    if connected?(socket) do
      Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "tenant:#{tenant_id}:tests")
    end

    # Initialize filters
    initial_filters = %{
      "enabled" => "all",
      "priority" => "all",
      "name" => ""
    }

    socket =
      socket
      |> assign(:page_title, "Test Management")
      |> assign(:current_scope, current_user)
      |> assign(:current_user, current_user)
      |> assign(:tenant_id, tenant_id)
      |> assign(:total_count, 0)
      |> assign(:displayed_count, 0)
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:active_filter_count, 0)
      |> assign(:filters_collapsed, false)
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:expanded_sections, %{})
      |> assign(:test_executions, %{})
      |> assign(:current_page, 1)
      |> assign(:per_page, @page_size)
      |> assign(:total_pages, 0)
      |> assign(:show_editor, false)
      |> assign(:selected_test, nil)
      |> assign(:timezone, "UTC")
      |> assign(:show_diff_modal, false)
      |> assign(:diff_candidate, nil)
      |> assign(:diff_test, nil)
      |> assign(:skipped_headers, MapSet.new())
      |> assign(:sort_field, :priority)
      |> assign(:sort_direction, :asc)
      |> assign(:selected_execution, nil)
      |> assign(:active_tab, "mocks")
      |> assign(:tabs, @tabs)
      |> assign(:url_params, %{})
      |> assign(:current_uri, "/tests")
      |> stream(:tests, [], reset: true)

    # Don't load tests here - handle_params will be called next and will load
    # tests for the correct tab based on URL params
    {:ok, socket}
  end

  @impl true
  def handle_params(params, _url, socket) do
    # Get tab from query params, default to "mocks"
    # Use tests_tab prefix to avoid conflicts with other pages' tabs
    tab = Map.get(params, "tests_tab", "mocks")
    valid_tabs = Enum.map(@tabs, & &1.id)
    active_tab = if tab in valid_tabs, do: tab, else: "mocks"

    # Load filters from URL params (using tests_ prefix)
    filters = load_filters_from_params(params)
    active_filter_count = count_active_filters(filters)

    # Get filters_collapsed state from URL params
    filters_collapsed = params["tests_filters_collapsed"] == "true"

    # Build url_params preserving all incoming params and adding/updating tests-specific ones
    url_params =
      params
      |> Map.put("tests_tab", active_tab)
      |> maybe_put_filter("tests_name", filters["name"], "")
      |> maybe_put_filter("tests_enabled", filters["enabled"], "all")
      |> maybe_put_filter("tests_priority", filters["priority"], "all")
      |> maybe_put_bool_param("tests_filters_collapsed", filters_collapsed, false)

    # Build current_uri from params for navbar link preservation
    current_uri = build_current_uri(url_params)

    # Determine scenarios-specific action from query params
    scenarios_action =
      case params["action"] do
        "new" -> :new
        "edit" -> :edit
        _ -> :index
      end

    # Store the URL params so we can use them for navigation links
    socket =
      socket
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> assign(:active_tab, active_tab)
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:active_filter_count, active_filter_count)
      |> assign(:filters_collapsed, filters_collapsed)
      |> assign(:scenarios_action, scenarios_action)
      |> then(fn socket ->
        # Only load tests for non-scenarios tabs
        if active_tab == "scenarios", do: socket, else: load_tests(socket)
      end)

    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp load_filters_from_params(params) do
    # Load filters from URL params using tests_ prefix
    # This ensures clearing filters actually clears them
    %{
      "name" => params["tests_name"] || "",
      "enabled" => params["tests_enabled"] || "all",
      "priority" => params["tests_priority"] || "all"
    }
  end

  # Helper to add filter param only if it differs from default
  defp maybe_put_filter(params, key, value, default)
       when value == default or value == "" or is_nil(value) do
    Map.delete(params, key)
  end

  defp maybe_put_filter(params, key, value, _default) do
    Map.put(params, key, value)
  end

  # Helper to add boolean param only if it differs from default
  defp maybe_put_bool_param(params, key, value, default) when value == default do
    Map.delete(params, key)
  end

  defp maybe_put_bool_param(params, key, value, _default) do
    Map.put(params, key, to_string(value))
  end

  defp apply_action(socket, :edit, %{"id" => id} = params) do
    # Load test with all necessary fields including query_params
    query =
      Test
      |> Ash.Query.load([:match_count, :update_candidates, :last_execution_result])
      |> Ash.Query.filter(id: id)

    case Ash.read_one(query, actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id) do
      {:ok, test} ->
        # Build return path from params (excluding "id")
        # This preserves filter state when returning from edit
        return_to =
          case Map.get(params, "return_to") do
            nil ->
              # Build return path from current params
              filter_params = Map.delete(params, "id")

              if map_size(filter_params) > 0 do
                "/tests?" <> URI.encode_query(filter_params)
              else
                nil
              end

            path ->
              path
          end

        socket
        |> assign(:page_title, "Edit Test")
        |> assign(:selected_test, test)
        |> assign(:show_editor, true)
        |> assign(:return_to, return_to)

      {:error, _} ->
        socket
        |> put_flash(:error, "Test not found")
        |> push_navigate(to: ~p"/tests")
    end
  end

  defp apply_action(socket, :new, params) do
    # Get type from query params, default to :mock
    test_type =
      case Map.get(params, "type") do
        "probe" -> :probe
        "spy" -> :spy
        _ -> :mock
      end

    type_label =
      case test_type do
        :probe -> "Probe"
        :spy -> "Spy"
        :mock -> "Mock"
      end

    # Build base test params
    base_test = %{
      type: test_type,
      enabled: true,
      priority: 100,
      conditions: %{},
      assertions: %{},
      response_headers: %{},
      response_text_body: "",
      status_code: 200,
      response_delay_ms: 0
    }

    # Add request-specific defaults
    selected_test =
      if test_type == :probe do
        Map.merge(base_test, %{
          target_url: "",
          target_method: "GET",
          timeout_ms: 30_000,
          cron_schedule: nil,
          schedule_enabled: false
        })
      else
        base_test
      end

    # Build return path from params (excluding "type" which is specific to :new)
    return_to =
      case Map.get(params, "return_to") do
        nil ->
          # Build return path from current params
          filter_params = Map.delete(params, "type")

          if map_size(filter_params) > 0 do
            "/tests?" <> URI.encode_query(filter_params)
          else
            nil
          end

        return_to when is_binary(return_to) ->
          return_to

        _ ->
          nil
      end

    socket
    |> assign(:page_title, "New #{type_label}")
    |> assign(:selected_test, selected_test)
    |> assign(:show_editor, true)
    |> assign(:return_to, return_to)
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:page_title, "Tests")
    |> assign(:selected_test, nil)
    |> assign(:show_editor, false)
    |> assign(:return_to, nil)
  end

  @impl true
  def handle_event("search", _params, socket) do
    Logger.info("[Tests] Performing search with filters: #{inspect(socket.assigns.filters)}")

    socket =
      socket
      |> assign(:current_page, 1)
      |> load_tests()

    {:noreply, socket}
  end

  def handle_event("update_filters", %{"filters" => filters}, socket) do
    Logger.info("[Tests] Updating filters: #{inspect(filters)}")

    # Push filters to URL, preserving other pages' params
    path = build_tests_url(socket.assigns.url_params, socket.assigns.active_tab, filters)
    {:noreply, push_patch(socket, to: path, replace: true)}
  end

  def handle_event("clear_filters", _params, socket) do
    initial_filters = %{
      "name" => "",
      "enabled" => "all",
      "priority" => "all"
    }

    # Push cleared filters to URL, preserving other pages' params
    path = build_tests_url(socket.assigns.url_params, socket.assigns.active_tab, initial_filters)
    {:noreply, push_patch(socket, to: path, replace: true)}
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

  def handle_event("toggle_filters", _params, socket) do
    new_collapsed = !socket.assigns.filters_collapsed

    # Update url_params with new collapsed state
    url_params =
      socket.assigns.url_params
      |> maybe_put_bool_param("tests_filters_collapsed", new_collapsed, false)

    # Build new URL and push patch
    current_uri = build_current_uri(url_params)
    {:noreply, push_patch(socket, to: current_uri, replace: true)}
  end

  def handle_event("select_tab", %{"tab" => tab_id}, socket) do
    Logger.info("[Tests] Switching to tab: #{tab_id}")

    # Push tab to URL, preserving current filters and other pages' params
    path = build_tests_url(socket.assigns.url_params, tab_id, socket.assigns.filters)
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("run_probe", %{"test-id" => test_id}, socket) do
    # Prevent double-execution if already running this test
    running_tests = socket.assigns[:running_probes] || MapSet.new()

    if MapSet.member?(running_tests, test_id) do
      {:noreply, notify_warning(socket, "Test is already running...")}
    else
      current_user = socket.assigns.current_user
      tenant_id = socket.assigns.tenant_id
      liveview_pid = self()

      socket =
        socket
        |> assign(:running_probes, MapSet.put(running_tests, test_id))
        |> notify_info("Running probe...")

      # Run in a Task to avoid blocking the LiveView
      Task.start(fn ->
        run_probe_task(test_id, tenant_id, current_user, liveview_pid)
      end)

      {:noreply, socket}
    end
  end

  def handle_event("toggle_enabled", %{"test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      # Get a fresh copy from the database - don't use cached state
      fresh_test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

      # Toggle based on the fresh database state
      new_enabled = !fresh_test.enabled

      result =
        fresh_test
        |> Ash.Changeset.for_update(
          :update,
          %{enabled: new_enabled},
          actor: current_user
        )
        |> Ash.update(tenant: tenant_id)

      case result do
        {:ok, updated_test} ->
          socket =
            socket
            |> notify_success("Test #{if(updated_test.enabled, do: "enabled", else: "disabled")}")
            |> load_tests()

          {:noreply, socket}

        {:error, changeset} ->
          Logger.error("Failed to toggle test: #{inspect(changeset)}")
          socket = notify_error(socket, "Failed to toggle test")
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Test not found with ID: #{test_id}")
        socket = notify_error(socket, "Test not found")
        {:noreply, socket}

      e ->
        Logger.error("Exception in toggle_enabled: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while toggling the test")
        {:noreply, socket}
    end
  end

  def handle_event("delete_test", %{"test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    try do
      # Get the test first
      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

      # Delete it
      result = Ash.destroy(test, actor: current_user, tenant: tenant_id)

      case result do
        :ok ->
          socket =
            socket
            |> notify_success("Test deleted")
            |> load_tests()

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete test: #{inspect(error)}")
          socket = notify_error(socket, "Failed to delete test")
          {:noreply, socket}
      end
    rescue
      Ash.Error.Query.NotFound ->
        Logger.error("Test not found with ID: #{test_id}")
        socket = notify_error(socket, "Test not found")
        {:noreply, socket}

      e ->
        Logger.error("Exception in delete_test: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while deleting the test")
        {:noreply, socket}
    end
  end

  def handle_event("toggle_expand", %{"test-id" => test_id}, socket) do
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

    # Load executions when expanding (if not already loaded)
    socket =
      if is_expanding and not Map.has_key?(test_executions, test_id) do
        load_test_executions(socket, test_id)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_event("close_editor", _, socket) do
    return_path = get_return_path(socket)

    socket =
      socket
      |> assign(:show_editor, false)
      |> assign(:selected_test, nil)
      |> push_navigate(to: return_path)

    {:noreply, socket}
  end

  def handle_event("check_for_updates", %{"test-id" => test_id}, socket) do
    tenant_id = socket.assigns.tenant_id
    _current_user = socket.assigns.current_user
    liveview_pid = self()

    socket = notify_info(socket, "Checking for updates...")

    # Run staleness check in a Task to avoid blocking the LiveView
    Task.start(fn ->
      # Simulate the worker job
      fake_job = %Oban.Job{
        args: %{"tenant_id" => tenant_id, "test_id" => test_id},
        worker: "ReactiveProxy.Workers.TestStalenessChecker"
      }

      # Run the worker's perform function
      case TestStalenessChecker.perform(fake_job) do
        {:ok, result} ->
          Logger.info("[Tests] Staleness check completed: #{inspect(result)}")
          # Send message back to LiveView to update the UI
          send(liveview_pid, {:staleness_check_complete, test_id, result})

        {:error, error} ->
          Logger.error("[Tests] Staleness check failed: #{inspect(error)}")

          send(
            liveview_pid,
            {:staleness_check_complete, test_id, %{error: true, message: inspect(error)}}
          )
      end
    end)

    {:noreply, socket}
  end

  def handle_event("view_diff", %{"candidate-id" => candidate_id, "test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    alias ReactiveProxy.Proxy.HttpExchange
    alias ReactiveProxy.Testing.TestUpdateCandidate

    # Load the candidate with all diff data
    candidate =
      Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

    # Load the test
    test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

    # Load the exchange to get the new status code (if status code changed)
    candidate =
      if candidate.status_code_changed do
        case Ash.get(HttpExchange, candidate.exchange_id, tenant: tenant_id, authorize?: false) do
          {:ok, exchange} ->
            # Add computed status code values to candidate map
            candidate
            |> Map.put(:status_code_old, test.status_code)
            |> Map.put(:status_code_new, exchange.status_code)

          {:error, _} ->
            # Exchange not found, just show "Changed" without values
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
      socket = notify_error(socket, "Failed to load diff data")
      {:noreply, socket}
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

      # Get the candidate and exchange
      candidate =
        Ash.get!(TestUpdateCandidate, candidate_id, actor: current_user, tenant: tenant_id)

      exchange =
        Ash.get!(ReactiveProxy.Proxy.HttpExchange, candidate.exchange_id,
          actor: current_user,
          tenant: tenant_id
        )

      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

      # Update the test with the exchange's response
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
          # Mark candidate as applied
          TestUpdateCandidate.apply_update(candidate, actor: current_user, tenant: tenant_id)

          # Update the test's update_available flag based on remaining pending candidates
          update_test_update_available_flag(test_id, current_user, tenant_id)

          socket =
            socket
            |> assign(:show_diff_modal, false)
            |> assign(:diff_candidate, nil)
            |> assign(:diff_test, nil)
            |> notify_success("Test updated successfully from exchange")
            |> load_tests()

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to apply update: #{inspect(error)}")
          socket = notify_error(socket, "Failed to apply update")
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in apply_update: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while applying the update")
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
          # Update the test's update_available flag based on remaining pending candidates
          update_test_update_available_flag(test_id, current_user, tenant_id)

          socket =
            socket
            |> assign(:show_diff_modal, false)
            |> assign(:diff_candidate, nil)
            |> assign(:diff_test, nil)
            |> notify_success("Update dismissed")
            |> load_tests()

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to dismiss update: #{inspect(error)}")
          socket = notify_error(socket, "Failed to dismiss update")
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in dismiss_update: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while dismissing the update")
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

      # Update only body-related fields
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

          # Update the test's update_available flag based on remaining pending candidates
          update_test_update_available_flag(test_id, current_user, tenant_id)

          socket =
            socket
            |> assign(:show_diff_modal, false)
            |> assign(:diff_candidate, nil)
            |> assign(:diff_test, nil)
            |> notify_success("Response body updated successfully")
            |> load_tests()

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to apply body update: #{inspect(error)}")
          socket = notify_error(socket, "Failed to apply body update")
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in apply_body_only: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while applying body update")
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
        {:noreply, notify_error(socket, "An error occurred while applying headers update")}
    end
  end

  def handle_event(
        "ignore_header_diff",
        %{"test-id" => test_id} = params,
        socket
      ) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    ignore_type = Map.get(params, "ignore-type", "all")

    try do
      alias ReactiveProxy.Testing.IgnoreRuleMatcher

      test = Ash.get!(Test, test_id, actor: current_user, tenant: tenant_id)

      # Determine which rule to add based on ignore type
      {rule, success_message} =
        case ignore_type do
          "value_changes" ->
            {%{"ignore_value_changes" => true},
             "Header value changes will be ignored in future diff checks"}

          _ ->
            # Default to "all" - ignore_all
            {%{"ignore_all" => true}, "All header changes will be ignored in future diff checks"}
        end

      updated_rules = IgnoreRuleMatcher.add_ignore_rule(test, "headers", rule)

      case Test.update(test, %{ignored_diff_patterns: updated_rules},
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, updated_test} ->
          socket =
            socket
            |> assign(:diff_test, updated_test)
            |> notify_success(success_message)

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to add header ignore rule: #{inspect(error)}")
          socket = notify_error(socket, "Failed to add ignore rule")
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in ignore_header_diff: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while adding ignore rule")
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

      case Test.update(test, %{status_code: status_code},
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, updated_test} ->
          socket =
            socket
            |> assign(:diff_test, updated_test)
            |> notify_success("Status code updated to #{status_code}")

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to apply status code: #{inspect(error)}")
          socket = notify_error(socket, "Failed to apply status code")
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in apply_status_code: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while applying status code")
        {:noreply, socket}
    end
  end

  def handle_event(
        "ignore_status_code_diff",
        %{"test-id" => test_id},
        socket
      ) do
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
          socket =
            socket
            |> notify_success("Status code changes will be ignored in future diff checks")

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to add status code ignore rule: #{inspect(error)}")
          socket = notify_error(socket, "Failed to add ignore rule")
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in ignore_status_code_diff: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while adding ignore rule")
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

      # Get current allowed codes and merge with new ones
      current_rules = test.ignored_diff_patterns || %{}
      status_rules = Map.get(current_rules, "status_code", %{})
      current_allowed = Map.get(status_rules, "allowed_status_codes", [])

      # Add all codes that aren't already in the list
      new_allowed = Enum.uniq(current_allowed ++ codes)

      rule = %{"set_allowed_status_codes" => new_allowed}
      updated_rules = IgnoreRuleMatcher.add_ignore_rule(test, "status_code", rule)

      case Test.update(test, %{ignored_diff_patterns: updated_rules},
             actor: current_user,
             tenant: tenant_id
           ) do
        {:ok, updated_test} ->
          codes_str = Enum.join(codes, ", ")

          socket =
            socket
            |> assign(:diff_test, updated_test)
            |> notify_success("Status codes #{codes_str} added to allowed list")

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to add allowed status codes: #{inspect(error)}")
          socket = notify_error(socket, "Failed to add allowed status codes")
          {:noreply, socket}
      end
    rescue
      e ->
        Logger.error("Exception in add_allowed_status_codes: #{inspect(e)}")
        socket = notify_error(socket, "An error occurred while adding allowed status codes")
        {:noreply, socket}
    end
  end

  def handle_event("save_test", %{"test" => test_params}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    selected_test = socket.assigns.selected_test

    # Prepare test params
    test_params = prepare_test_params(test_params)

    result =
      if selected_test && Map.has_key?(selected_test, :id) do
        # For update, don't include tenant_id in params
        Test.update!(selected_test.id, test_params, actor: current_user, tenant: tenant_id)
      else
        # For create, include tenant_id in params
        Test.create!(Map.put(test_params, :tenant_id, tenant_id),
          actor: current_user,
          tenant: tenant_id
        )
      end

    case result do
      test when not is_nil(test) ->
        return_path = get_return_path(socket)

        socket =
          socket
          |> notify_success(
            if(selected_test && Map.has_key?(selected_test, :id),
              do: "Test updated",
              else: "Test created"
            )
          )
          |> assign(:show_editor, false)
          |> assign(:selected_test, nil)
          |> load_tests()
          |> push_navigate(to: return_path)

        {:noreply, socket}
    end
  rescue
    error ->
      Logger.error("Failed to save test: #{inspect(error)}")
      socket = notify_error(socket, "Failed to save test")
      {:noreply, socket}
  end

  def handle_event("refresh_executions", %{"test-id" => test_id}, socket) do
    Logger.info("[Tests] Refreshing executions for test: #{test_id}")
    socket = load_test_executions(socket, test_id)

    # Re-stream the test to trigger UI update (required for streams)
    case find_test_in_stream(socket, test_id) do
      {:ok, test} ->
        {:noreply, stream_insert(socket, :tests, test)}

      :not_found ->
        {:noreply, socket}
    end
  end

  def handle_event("toggle_section", %{"test-id" => test_id, "section" => section}, socket) do
    Logger.debug("[Tests] toggle_section: test_id=#{test_id}, section=#{section}")

    expanded_sections = socket.assigns.expanded_sections
    test_sections = Map.get(expanded_sections, test_id, %{})
    is_expanded = Map.get(test_sections, section, false)

    updated_test_sections = Map.put(test_sections, section, !is_expanded)
    updated_expanded_sections = Map.put(expanded_sections, test_id, updated_test_sections)

    # Need to re-insert stream item to trigger re-render
    socket = assign(socket, :expanded_sections, updated_expanded_sections)

    # Find and re-stream the test to force UI update
    case find_test_in_stream(socket, test_id) do
      {:ok, test} ->
        {:noreply, stream_insert(socket, :tests, test)}

      :not_found ->
        {:noreply, socket}
    end
  end

  def handle_event("show_execution_details", %{"execution-id" => execution_id}, socket) do
    Logger.debug("[Tests] show_execution_details: execution_id=#{execution_id}")

    # Find the execution in test_executions
    execution =
      socket.assigns.test_executions
      |> Map.values()
      |> List.flatten()
      |> Enum.find(&(&1.id == execution_id))

    if execution do
      {:noreply, assign(socket, :selected_execution, execution)}
    else
      Logger.warning("[Tests] Execution not found: #{execution_id}")
      {:noreply, socket}
    end
  end

  def handle_event("close_execution_details", _params, socket) do
    {:noreply, assign(socket, :selected_execution, nil)}
  end

  def handle_event("stop_propagation", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("client_expanded_row", %{"id" => test_id}, socket) do
    # Handle expand from client-side (RowExpander hook)
    Logger.debug("[Tests] client_expanded_row for test_id: #{test_id}")

    expanded_rows = MapSet.put(socket.assigns.expanded_rows, test_id)
    test_executions = socket.assigns.test_executions

    Logger.debug("[Tests] test_executions keys: #{inspect(Map.keys(test_executions))}")
    Logger.debug("[Tests] Has key? #{Map.has_key?(test_executions, test_id)}")

    socket = assign(socket, :expanded_rows, expanded_rows)

    # Load executions if not already loaded
    socket =
      if Map.has_key?(test_executions, test_id) do
        Logger.debug("[Tests] Executions already loaded for test_id: #{test_id}")
        socket
      else
        Logger.debug("[Tests] Loading executions for test_id: #{test_id}")
        socket = load_test_executions(socket, test_id)

        # Force re-render of the stream item by getting fresh test data and streaming it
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

    {:noreply, socket}
  end

  def handle_event("client_collapsed_row", %{"id" => test_id}, socket) do
    # Handle collapse from client-side (RowExpander hook)
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, test_id)
    socket = assign(socket, :expanded_rows, expanded_rows)

    # Force re-render of the stream item to update classes
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    socket =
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

    {:noreply, socket}
  end

  def handle_event("client_collapsed_rule", %{"id" => test_id}, socket) do
    # Handle collapse from client-side (RowExpander hook - alternate event name)
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, test_id)
    socket = assign(socket, :expanded_rows, expanded_rows)

    # Force re-render of the stream item to update classes
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    socket =
      case Ash.get(Test, test_id, actor: current_user, tenant: tenant_id) do
        {:ok, test} ->
          stream_insert(socket, :tests, test)

        {:error, _} ->
          socket
      end

    {:noreply, socket}
  end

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
        socket = reset_diff_modal_and_notify(socket, message)
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to apply headers update: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to apply headers update")}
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

  defp reset_diff_modal_and_notify(socket, message) do
    socket
    |> assign(:show_diff_modal, false)
    |> assign(:diff_candidate, nil)
    |> assign(:diff_test, nil)
    |> assign(:skipped_headers, MapSet.new())
    |> notify_success(message)
    |> load_tests()
  end

  # Private helper for finding tests in stream
  defp find_test_in_stream(socket, test_id) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    case Ash.get(Test, test_id,
           actor: current_user,
           tenant: tenant_id,
           load: [:match_count, :update_candidates]
         ) do
      {:ok, test} -> {:ok, test}
      {:error, _} -> :not_found
    end
  end

  defp run_probe_task(test_id, tenant_id, current_user, liveview_pid) do
    case Ash.get(Test, test_id, actor: current_user, tenant: tenant_id) do
      {:ok, test} ->
        execute_probe_and_notify(test, test_id, tenant_id, current_user, liveview_pid)

      {:error, _} ->
        send(liveview_pid, {:probe_error, test_id, :not_found})
    end
  end

  defp execute_probe_and_notify(test, test_id, tenant_id, current_user, liveview_pid) do
    case ProbeExecutor.execute(test, tenant_id, triggered_by: :manual, actor: current_user) do
      {:ok, execution} -> send(liveview_pid, {:probe_complete, test_id, execution})
      {:error, error} -> send(liveview_pid, {:probe_error, test_id, error})
    end
  end

  # Handle info callbacks from Editor LiveComponent
  @impl true
  def handle_info({:test_saved, action}, socket) do
    message =
      case action do
        :created -> "Test created successfully"
        :updated -> "Test updated successfully"
        _ -> "Test saved successfully"
      end

    socket =
      socket
      |> notify_success(message)
      |> assign(:show_editor, false)
      |> assign(:selected_test, nil)
      |> load_tests()

    {:noreply, socket}
  end

  @impl true
  def handle_info({:update_editor_test, updated_test}, socket) do
    Logger.debug("[TestsLive] ===== RECEIVED UPDATED TEST FROM EDITOR =====")

    Logger.debug(
      "[TestsLive] updated_test.assertions: #{inspect(Map.get(updated_test, :assertions), pretty: true)}"
    )

    Logger.debug("[TestsLive] Assigning to :selected_test")
    {:noreply, assign(socket, :selected_test, updated_test)}
  end

  def handle_info({:test_canceled}, socket) do
    socket =
      socket
      |> assign(:show_editor, false)
      |> assign(:selected_test, nil)

    {:noreply, socket}
  end

  def handle_info({:update_test_conditions, updated_test}, socket) do
    # Update the selected_test with the new conditions from the editor
    {:noreply, assign(socket, :selected_test, updated_test)}
  end

  def handle_info({:probe_complete, test_id, execution}, socket) do
    Logger.info("[Tests] Request test #{test_id} completed: #{execution.execution_result}")

    message =
      case execution.execution_result do
        :success -> "Request test passed!"
        :failure -> "Request test failed: #{execution.failure_reason || "Spys failed"}"
        :timeout -> "Request test timed out"
        :error -> "Request test error: #{execution.failure_reason || "Unknown error"}"
      end

    # Clear running state for this test
    running_tests = socket.assigns[:running_probes] || MapSet.new()

    socket =
      socket
      |> assign(:running_probes, MapSet.delete(running_tests, test_id))
      |> then(fn s ->
        if execution.execution_result == :success do
          notify_success(s, message)
        else
          notify_error(s, message)
        end
      end)
      |> load_tests()
      # Reload executions for this test so the new execution appears in recent executions
      |> load_test_executions(test_id)

    {:noreply, socket}
  end

  def handle_info({:probe_error, test_id, error}, socket) do
    Logger.error("[Tests] Request test #{test_id} failed to execute: #{inspect(error)}")

    # Clear running state for this test
    running_tests = socket.assigns[:running_probes] || MapSet.new()

    socket =
      socket
      |> assign(:running_probes, MapSet.delete(running_tests, test_id))
      |> notify_error("Failed to execute probe")

    {:noreply, socket}
  end

  def handle_info({:staleness_check_complete, test_id, result}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    Logger.info("[Tests] Staleness check complete for test #{test_id}: #{inspect(result)}")

    # Reload the test with update_candidates to get the latest state
    socket =
      case Test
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
          # Update the stream with fresh test data
          socket = stream_insert(socket, :tests, test)

          # Notify user based on results
          socket =
            cond do
              not result.test_found ->
                notify_error(socket, "Test not found or not eligible for staleness check")

              Map.get(result, :error, false) ->
                notify_error(socket, "An error occurred while checking for updates")

              result.candidates_created > 0 ->
                notify_success(
                  socket,
                  "Found #{result.candidates_created} update(s) for this test"
                )

              true ->
                notify_info(socket, "No updates found - your test is up to date")
            end

          socket

        {:ok, nil} ->
          Logger.warning("[Tests] Test #{test_id} not found when reloading after staleness check")
          notify_error(socket, "Test not found")

        {:error, error} ->
          Logger.error("[Tests] Failed to reload test #{test_id}: #{inspect(error)}")
          notify_error(socket, "Failed to reload test data")
      end

    {:noreply, socket}
  end

  def handle_info({:test_execution, test_id, _execution_result}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    # Reload executions if the section is currently expanded
    # Note: expanded_sections uses string keys (from HTML phx-value-test-id)
    test_id_string = to_string(test_id)

    executions_expanded =
      socket.assigns.expanded_sections
      |> Map.get(test_id_string, %{})
      |> Map.get("executions", false)

    socket =
      if executions_expanded do
        load_test_executions(socket, test_id_string)
      else
        socket
      end

    # Reload the test to get the updated last_execution_result
    socket =
      case Test
           |> Ash.Query.filter(id == ^test_id)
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
             :response_delay_ms
           ])
           |> Ash.read_one(actor: current_user, tenant: tenant_id) do
        {:ok, test} when not is_nil(test) ->
          # Update the stream with fresh test data
          stream_insert(socket, :tests, test)

        {:ok, nil} ->
          Logger.debug("[Tests] Test #{test_id} not found when updating execution result")
          socket

        {:error, error} ->
          Logger.error("[Tests] Failed to reload test #{test_id}: #{inspect(error)}")
          socket
      end

    {:noreply, socket}
  end

  # Handle ScenariosTab notifications
  def handle_info({:scenarios_tab_notify, level, message}, socket) do
    socket =
      case level do
        :success -> notify_success(socket, message)
        :error -> notify_error(socket, message)
        :info -> notify_info(socket, message)
        :warning -> notify_warning(socket, message)
        _ -> notify_info(socket, message)
      end

    {:noreply, socket}
  end

  # Handle ScenariosTab navigation
  def handle_info({:scenarios_tab_navigate, :index}, socket) do
    # Navigate to scenarios tab without edit params
    path = build_tests_url(socket.assigns.url_params, "scenarios", socket.assigns.filters)
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_info({:scenarios_tab_navigate, :new}, socket) do
    # Navigate to new scenario
    {:noreply, push_patch(socket, to: ~p"/tests?tests_tab=scenarios&action=new")}
  end

  def handle_info({:scenarios_tab_navigate, {:edit, scenario_id}}, socket) do
    # Navigate to edit scenario using query params
    {:noreply,
     push_patch(socket, to: "/tests?tests_tab=scenarios&action=edit&scenario_id=#{scenario_id}")}
  end

  # Handle TestsListTab notifications
  def handle_info({:tests_list_tab_notify, level, message}, socket) do
    socket =
      case level do
        :success -> notify_success(socket, message)
        :error -> notify_error(socket, message)
        :info -> notify_info(socket, message)
        :warning -> notify_warning(socket, message)
        _ -> notify_info(socket, message)
      end

    {:noreply, socket}
  end

  # Handle TestsListTab navigation
  def handle_info({:tests_list_tab_navigate, :new, test_type}, socket) do
    url_params = socket.assigns.url_params || %{}
    # Include current params (tab, filters) so we can return to the same state
    params = Map.put(url_params, "type", to_string(test_type))
    {:noreply, push_navigate(socket, to: ~p"/tests/new?#{params}")}
  end

  def handle_info({:tests_list_tab_navigate, {:edit, test_id}}, socket) do
    url_params = socket.assigns.url_params || %{}

    {:noreply,
     push_navigate(socket, to: ~p"/tests/#{test_id}/edit?#{Map.delete(url_params, "id")}")}
  end

  # Handle TestsListTab filter changes
  def handle_info({:tests_list_tab_filters_changed, filters}, socket) do
    path = build_tests_url(socket.assigns.url_params, socket.assigns.active_tab, filters)
    {:noreply, push_patch(socket, to: path, replace: true)}
  end

  # Handle TestsListTab filters collapsed state
  def handle_info({:tests_list_tab_filters_collapsed, collapsed}, socket) do
    url_params =
      Map.put(socket.assigns.url_params, "tests_filters_collapsed", to_string(collapsed))

    current_uri = build_current_uri(url_params)

    socket =
      socket
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> assign(:filters_collapsed, collapsed)

    {:noreply, push_patch(socket, to: current_uri, replace: true)}
  end

  # Handle TestsListTab probe completion
  def handle_info({:tests_list_probe_complete, component_id, test_id, execution}, socket) do
    send_update(TestsListTab,
      id: component_id,
      probe_complete: %{test_id: test_id, execution: execution}
    )

    socket = notify_success(socket, "Probe completed: #{execution.execution_result}")
    {:noreply, socket}
  end

  def handle_info({:tests_list_probe_error, component_id, test_id, error}, socket) do
    send_update(TestsListTab,
      id: component_id,
      probe_error: %{test_id: test_id, error: error}
    )

    socket = notify_error(socket, "Probe failed: #{inspect(error)}")
    {:noreply, socket}
  end

  # Handle TestsListTab staleness check completion
  def handle_info({:tests_list_staleness_check_complete, component_id, test_id, result}, socket) do
    send_update(TestsListTab,
      id: component_id,
      staleness_check_complete: %{test_id: test_id, result: result}
    )

    message =
      cond do
        result[:error] -> "Check failed: #{result[:message]}"
        result[:updates_found] > 0 -> "Found #{result[:updates_found]} update(s)"
        true -> "No updates found"
      end

    socket = notify_info(socket, message)
    {:noreply, socket}
  end

  # Private functions

  @doc """
  Renders a diff with syntax highlighting.
  Added lines (+ ) are green, removed lines (- ) are red, unchanged lines (  ) are gray.
  """
  attr :diff, :string, required: true
  attr :class, :string, default: ""

  def colorized_diff(assigns) do
    lines =
      (assigns.diff || "")
      |> String.split("\n")
      |> Enum.map(fn line ->
        cond do
          String.starts_with?(line, "+ ") ->
            {:added, line}

          String.starts_with?(line, "- ") ->
            {:removed, line}

          true ->
            {:unchanged, line}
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

  defp update_test_update_available_flag(test_id, current_user, tenant_id) do
    import Ecto.Query

    # Check if there are any remaining pending candidates for this test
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

    # Update the test's update_available flag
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
    active_tab = socket.assigns.active_tab
    offset = (page - 1) * per_page

    # Get tab filter
    tab_config = Enum.find(@tabs, fn t -> t.id == active_tab end)
    tab_type_filter = tab_config && tab_config.filter

    # Build base query with filters at database level
    base_query =
      Test
      |> apply_query_filters(filters)
      |> maybe_filter_by_tab_type(tab_type_filter)

    # Get total count of filtered results
    total_count =
      case Ash.count(base_query, actor: current_user, tenant: tenant_id) do
        {:ok, count} -> count
        _ -> 0
      end

    # Apply sorting and pagination
    paginated_query =
      base_query
      |> Ash.Query.sort([{sort_field, sort_direction}])
      |> Ash.Query.offset(offset)
      |> Ash.Query.limit(per_page)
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
        :ignored_diff_patterns,
        :query_params
      ])

    # Fetch paginated results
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

  # Build Ash query filters from filter params
  defp apply_query_filters(query, filters) do
    query
    |> maybe_filter_by_search(filters["all"])
    |> maybe_filter_by_name(filters["name"])
    |> maybe_filter_by_type(filters["type"])
    |> maybe_filter_by_enabled(filters["enabled"])
    |> maybe_filter_by_priority(filters["priority"])
  end

  defp maybe_filter_by_search(query, nil), do: query
  defp maybe_filter_by_search(query, ""), do: query

  defp maybe_filter_by_search(query, search) do
    search_term = "%#{search}%"
    Ash.Query.filter(query, ilike(name, ^search_term) or ilike(description, ^search_term))
  end

  defp maybe_filter_by_name(query, nil), do: query
  defp maybe_filter_by_name(query, ""), do: query

  defp maybe_filter_by_name(query, name) do
    search_term = "%#{name}%"
    Ash.Query.filter(query, ilike(name, ^search_term) or ilike(description, ^search_term))
  end

  defp maybe_filter_by_type(query, "all"), do: query
  defp maybe_filter_by_type(query, nil), do: query

  defp maybe_filter_by_type(query, "mock") do
    Ash.Query.filter(query, type == :mock)
  end

  defp maybe_filter_by_type(query, "spy") do
    Ash.Query.filter(query, type == :spy)
  end

  defp maybe_filter_by_type(query, "probe") do
    Ash.Query.filter(query, type == :probe)
  end

  defp maybe_filter_by_type(query, _), do: query

  defp maybe_filter_by_enabled(query, "all"), do: query
  defp maybe_filter_by_enabled(query, nil), do: query

  defp maybe_filter_by_enabled(query, "enabled") do
    Ash.Query.filter(query, enabled == true)
  end

  defp maybe_filter_by_enabled(query, "disabled") do
    Ash.Query.filter(query, enabled == false)
  end

  defp maybe_filter_by_enabled(query, _), do: query

  defp maybe_filter_by_priority(query, "all"), do: query
  defp maybe_filter_by_priority(query, nil), do: query

  defp maybe_filter_by_priority(query, "high") do
    # High priority: 1-50
    Ash.Query.filter(query, priority <= 50)
  end

  defp maybe_filter_by_priority(query, "normal") do
    # Normal priority: 51-150
    Ash.Query.filter(query, priority > 50 and priority <= 150)
  end

  defp maybe_filter_by_priority(query, "low") do
    # Low priority: > 150
    Ash.Query.filter(query, priority > 150)
  end

  defp maybe_filter_by_priority(query, _), do: query

  defp maybe_filter_by_tab_type(query, nil), do: query

  defp maybe_filter_by_tab_type(query, type) when is_atom(type) do
    Ash.Query.filter(query, type == ^type)
  end

  defp count_active_filters(filters) do
    Enum.count(filters, fn {key, value} ->
      key not in ["row_limit"] and
        value not in [nil, "", "all", []]
    end)
  end

  defp prepare_test_params(params) do
    params
    |> Map.update("enabled", true, fn v -> v == "true" end)
    |> Map.update("priority", 100, &String.to_integer/1)
    |> Map.update("status_code", 200, &String.to_integer/1)
    |> Map.update("response_delay_ms", 0, &String.to_integer/1)
    |> decode_json_fields()
  end

  defp decode_json_fields(params) do
    params
    |> Map.update("response_headers", %{}, &decode_json/1)
    |> Map.update("conditions", %{}, &decode_json/1)
    |> Map.update("assertions", %{}, &decode_json/1)
  end

  defp decode_json(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> decoded
      _ -> %{}
    end
  end

  defp decode_json(value), do: value

  # Helper function to format condition for display
  def format_condition(condition) when is_map(condition) do
    format_condition_by_type(condition["type"], condition)
  end

  def format_condition(_), do: "Invalid condition"

  defp format_condition_by_type("header", c) do
    "Header: #{c["field"]} #{c["operator"]} #{c["value"]}"
  end

  defp format_condition_by_type("path", c) do
    "Path #{c["operator"] || "matches"} #{c["pattern"]}"
  end

  defp format_condition_by_type("method", c), do: "Method = #{c["value"]}"
  defp format_condition_by_type("protocol", c), do: "Protocol = #{c["value"]}"

  defp format_condition_by_type("query", c) do
    "Query: #{c["field"]} #{c["operator"]} #{c["value"]}"
  end

  defp format_condition_by_type("port", c) do
    "Port #{c["operator"] || "="} #{c["value"]}"
  end

  defp format_condition_by_type(type, c) do
    "#{type || "unknown"}: #{c["value"] || c["pattern"] || ""}"
  end

  @doc """
  Formats match type for display.
  """
  def format_match_type(:header), do: "Header Match"
  def format_match_type(:conditions), do: "Conditions Match"
  def format_match_type(_), do: "Unknown"

  @doc """
  Prettifies body content for display based on content type.
  """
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

  @doc """
  Extracts content-type from headers map.
  """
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

  # Get the return path from socket assigns, defaulting to /tests
  defp get_return_path(socket) do
    case Map.get(socket.assigns, :return_to) do
      nil -> ~p"/tests"
      return_to when is_binary(return_to) -> return_to
      _ -> ~p"/tests"
    end
  end

  # Load test executions for a specific test
  defp load_test_executions(socket, test_id) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    Logger.debug("[Tests] Loading last 10 executions for test #{test_id}")

    try do
      # Query test executions - show the 10 most recent
      executions =
        TestExecution
        |> Ash.Query.for_read(:read, %{},
          actor: current_user,
          authorize?: false,
          tenant: tenant_id
        )
        |> Ash.Query.filter(test_id == ^test_id)
        |> Ash.Query.sort(inserted_at: :desc)
        |> Ash.Query.limit(10)
        |> Ash.Query.load([:http_exchange, :test])
        |> Ash.read!()

      Logger.debug("[Tests] Loaded #{length(executions)} executions for test #{test_id}")

      # Store in socket assigns
      test_executions = Map.put(socket.assigns.test_executions, test_id, executions)
      assign(socket, :test_executions, test_executions)
    rescue
      e ->
        Logger.error("[Tests] Failed to load executions for test #{test_id}: #{inspect(e)}")
        # Return socket with empty list on error
        test_executions = Map.put(socket.assigns.test_executions, test_id, [])
        assign(socket, :test_executions, test_executions)
    end
  end

  # Helper function to format assertion values for display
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

  defp format_assertion_by_type("response_body", assertion) do
    format_body_assertion(assertion)
  end

  defp format_assertion_by_type("request_body", assertion) do
    format_body_assertion(assertion)
  end

  defp format_assertion_by_type(_, assertion) do
    assertion["value"] || assertion["expected"] || ""
  end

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

  defp build_current_uri(params) when is_map(params) do
    # Remove the "id" param if present (used for edit route)
    # Also exclude nested maps (like "filters") since URI.encode_query doesn't support them
    query_params =
      params
      |> Map.drop(["id"])
      |> Enum.filter(fn
        {_key, value} when is_map(value) -> false
        {_key, list} when is_list(list) -> false
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.into(%{})

    if map_size(query_params) > 0 do
      "/tests?" <> URI.encode_query(query_params)
    else
      "/tests"
    end
  end

  defp build_tests_url(url_params, tab, filters) do
    # Build query params preserving other pages' params (like monitor_tab)
    # and updating tests-specific params with tests_ prefix
    params =
      url_params
      # Update tests-specific params
      |> Map.put("tests_tab", tab)
      |> maybe_put_filter("tests_name", filters["name"], "")
      |> maybe_put_filter("tests_enabled", filters["enabled"], "all")
      |> maybe_put_filter("tests_priority", filters["priority"], "all")
      # Remove nested maps and other non-serializable values
      |> Enum.filter(fn
        {_key, value} when is_map(value) -> false
        {_key, list} when is_list(list) -> false
        {"id", _} -> false
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.into(%{})

    if map_size(params) > 0 do
      "/tests?" <> URI.encode_query(params)
    else
      "/tests"
    end
  end

  # Allowed sort fields for tests
  @sort_fields ~w(name priority type enabled match_count inserted_at)a

  defp parse_sort_field(nil), do: :priority
  defp parse_sort_field(""), do: :priority

  defp parse_sort_field(field) when is_binary(field) do
    field_atom = String.to_existing_atom(field)

    if field_atom in @sort_fields do
      field_atom
    else
      :priority
    end
  rescue
    ArgumentError -> :priority
  end

  defp parse_sort_direction(nil), do: :asc
  defp parse_sort_direction("asc"), do: :asc
  defp parse_sort_direction("desc"), do: :desc
  defp parse_sort_direction(_), do: :asc
end
