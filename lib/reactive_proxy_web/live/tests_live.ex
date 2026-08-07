defmodule ReactiveProxyWeb.TestsLive do
  @moduledoc """
  LiveView for managing tests (mocks and assertions).
  """

  use ReactiveProxyWeb, :live_view
  use ReactiveProxyWeb.PaletteAction
  require Logger
  require Ash.Query
  import ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxy.Features
  alias ReactiveProxy.StreamTypes
  alias ReactiveProxy.Testing.ProbeExecutor
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution
  alias ReactiveProxy.Testing.{TestsCompiler, TestsRuntime, TestsStorage}
  alias ReactiveProxyWeb.{JsonFormatter, XmlFormatter}
  alias ReactiveProxyWeb.Live.Hooks.VisibilityHook
  alias ReactiveProxyWeb.Tests.ExecutionsTab
  alias ReactiveProxyWeb.Tests.ScenariosTab
  alias ReactiveProxyWeb.Tests.TestsListTab

  # Note: @page_size removed - tests loading is handled by TestsListTab component
  # Base tabs - filtered at runtime based on feature flags
  @all_tabs [
    %{id: "mocks_spies", label: "Mocks & Spies", filter: [:mock, :spy]},
    %{id: "probes", label: "Probes", filter: :probe, feature: :probes_enabled},
    %{id: "scenarios", label: "Scenarios", filter: :scenario, feature: :scenarios_enabled},
    %{id: "executions", label: "Executions", filter: :execution}
  ]

  # Filter tabs based on feature flags
  defp enabled_tabs do
    Enum.filter(@all_tabs, fn tab ->
      case Map.get(tab, :feature) do
        nil -> true
        :probes_enabled -> Features.probes_enabled?()
        :scenarios_enabled -> Features.scenarios_enabled?()
        _ -> true
      end
    end)
  end

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  # Memory check interval (5 seconds)
  @memory_check_interval 30_000

  @impl true
  def mount(_params, _session, socket) do
    Logger.info("[Tests] Mounting TestsLive")

    # Get tenant from current user
    current_user = socket.assigns[:current_user]
    tenant_id = current_user.current_tenant_id

    # Subscribe and attach visibility hook if connected
    socket =
      if connected?(socket) do
        Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "tenant:#{tenant_id}:tests")

        # Live test-execution updates for the Executions tab (batched via
        # StreamBuffer). handle_params activates/deactivates the stream
        # based on the visible tab.
        if tenant_id do
          ReactiveProxy.StreamBuffer.subscribe([test_executions_stream(tenant_id)], self())
        end

        socket
        |> VisibilityHook.attach(
          restart_timer: {:update_memory, @memory_check_interval},
          on_visible: fn s ->
            tab = Map.get(s.assigns, :active_tab, "mocks_spies")

            send_update(TestsListTab,
              id: "tests-list-tab-#{tab}",
              action: :refresh
            )

            s
          end
        )
        |> then(fn s ->
          if Application.get_env(:reactive_proxy, :show_navbar_memory, false) do
            Process.send_after(self(), :update_memory, @memory_check_interval)
          end

          s
        end)
      else
        socket
        |> assign(:tab_hidden, false)
        |> assign(:woke_from_hibernation, false)
      end

    # Initialize filters
    initial_filters = %{
      "enabled" => "all",
      "priority" => "all",
      "name" => ""
    }

    # Note: Test list state (expanded_rows, expanded_sections, test_executions)
    # is initialized here but also managed by TestsListTab component
    socket =
      socket
      |> assign(:page_title, "Test Management")
      |> assign(:current_scope, current_user)
      |> assign(:memory_usage, format_memory(get_memory()))
      |> assign(:current_user, current_user)
      |> assign(:tenant_id, tenant_id)
      # Filter state - used for URL param handling, passed to TestsListTab
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:active_filter_count, 0)
      |> assign(:filters_collapsed, false)
      # Editor modal state - managed by parent
      |> assign(:show_editor, false)
      |> assign(:show_history_modal, false)
      |> assign(:selected_test, nil)
      |> assign(:timezone, current_user.timezone || "UTC")
      # Tab navigation state - nil until handle_params resolves the tests_tab
      # param, so the first handle_params always syncs the active streams
      |> assign(:active_tab, nil)
      |> assign(:tabs, enabled_tabs())
      # Feature flags
      |> assign(:probes_enabled, Features.probes_enabled?())
      |> assign(:scenarios_enabled, Features.scenarios_enabled?())
      |> assign(:url_params, %{})
      |> assign(:current_uri, "/tests")
      # Test list state - needed by handle_event/handle_info handlers
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:expanded_sections, %{})
      |> assign(:test_executions, %{})
      # Compilation state - used by compilation controls in parent template
      |> assign(:compilation_status, nil)
      |> assign(:compiling, false)
      |> assign(:available_versions, [])
      |> assign(:active_version, nil)
      |> assign(:selected_version, nil)
      |> assign(:current_page, 1)
      |> assign(:per_page, 20)
      |> assign(:sort_field, :priority)
      |> assign(:sort_direction, :asc)
      |> load_compilation_status()

    # Don't load tests here - handle_params will be called next and will load
    # tests for the correct tab based on URL params
    {:ok, socket}
  end

  @impl true
  def handle_params(params, _url, socket) do
    # Check for tenant change from URL param (per-tab tenant support)
    socket = maybe_handle_tenant_change(socket, params)

    # Get tab from query params, default to "mocks"
    # Use tests_tab prefix to avoid conflicts with other pages' tabs
    tab = Map.get(params, "tests_tab", "mocks_spies")
    # Support legacy "mocks" and "spies" tab IDs from old URLs
    tab =
      case tab do
        "mocks" -> "mocks_spies"
        "spies" -> "mocks_spies"
        other -> other
      end

    tabs = enabled_tabs()
    valid_tabs = Enum.map(tabs, & &1.id)
    active_tab = if tab in valid_tabs, do: tab, else: "mocks_spies"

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
      |> maybe_put_filter("tests_type", filters["type"], "all")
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

    tab_changed = active_tab != socket.assigns.active_tab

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
      |> then(fn s ->
        # Reload compilation status for the new tab (shows type-specific versions)
        if active_tab in ["mocks", "spies"], do: load_compilation_status(s), else: s
      end)

    socket =
      if tab_changed do
        sync_test_execution_streams(socket, active_tab)
      else
        socket
      end

    # Shared `paused` URL param (same key the monitor uses) is the source of
    # truth for the Executions tab pause state.
    socket = sync_executions_pause(socket, params["paused"] == "true")

    # Note: Tests are loaded by TestsListTab component, not here (avoids duplicate loading)

    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  # Apply a `paused` URL-param change: update StreamBuffer delivery and inform
  # the Executions tab component. On the very first handle_params the component
  # is not rendered yet — it initializes from the `initial_paused` prop instead
  # (hence the `previous != nil` guard).
  defp sync_executions_pause(socket, new_paused) do
    previous = socket.assigns[:executions_paused]

    if previous == new_paused do
      socket
    else
      if connected?(socket) and socket.assigns.tenant_id do
        ReactiveProxy.StreamBuffer.update_pause_state(
          self(),
          test_executions_stream(socket.assigns.tenant_id),
          new_paused
        )
      end

      if previous != nil and socket.assigns.active_tab == "executions" do
        send_update(ExecutionsTab, id: "executions-tab", set_paused: new_paused)
      end

      assign(socket, :executions_paused, new_paused)
    end
  end

  @impl true
  def terminate(_reason, socket) do
    if connected?(socket) do
      ReactiveProxy.StreamBuffer.unsubscribe(self())
    end

    :ok
  end

  defp test_executions_stream(tenant_id) do
    StreamTypes.test_executions(StreamTypes.normalize_tenant_id(tenant_id))
  end

  # Only consume the test_executions stream while the Executions tab is visible
  defp sync_test_execution_streams(socket, tab) do
    if connected?(socket) and socket.assigns.tenant_id do
      streams =
        if tab == "executions",
          do: [test_executions_stream(socket.assigns.tenant_id)],
          else: []

      ReactiveProxy.StreamBuffer.update_active_streams(self(), streams)
    end

    socket
  end

  defp load_filters_from_params(params) do
    # Load filters from URL params using tests_ prefix
    # This ensures clearing filters actually clears them
    %{
      "name" => params["tests_name"] || "",
      "enabled" => params["tests_enabled"] || "all",
      "priority" => params["tests_priority"] || "all",
      "type" => params["tests_type"] || "all"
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
                "/tests?" <> SafeParams.encode_query(filter_params)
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

      {:error, error} ->
        Logger.warning("Test not found for edit #{id}: #{inspect(error)}")

        socket
        |> put_flash(:error, "Test not found")
        |> push_navigate(to: ~p"/tests")
    end
  end

  defp apply_action(socket, :history, %{"id" => id} = _params) do
    if ReactiveProxy.Licensing.feature_enabled?(:version_history) do
      case Ash.get(Test, id, actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id) do
        {:ok, test} ->
          url_params = socket.assigns.url_params || %{}
          filter_params = Map.delete(url_params, "id")

          return_to =
            if map_size(filter_params) > 0,
              do: "/tests?" <> SafeParams.encode_query(filter_params),
              else: "/tests"

          socket
          |> assign(:page_title, "Test History")
          |> assign(:selected_test, test)
          |> assign(:show_history_modal, true)
          |> assign(:return_to, return_to)

        {:error, error} ->
          Logger.warning("Test not found for history #{id}: #{inspect(error)}")

          socket
          |> put_flash(:error, "Test not found")
          |> push_navigate(to: ~p"/tests")
      end
    else
      push_navigate(socket, to: ~p"/tests")
    end
  end

  defp apply_action(socket, :new, params) do
    test_type = parse_test_type(params["type"])
    selected_test = build_new_test(test_type)
    return_to = build_return_path(params)

    socket
    |> assign(:page_title, "New #{type_label(test_type)}")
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

  # Helper functions for apply_action
  defp parse_test_type("probe"), do: :probe
  defp parse_test_type("spy"), do: :spy
  defp parse_test_type(_), do: :mock

  defp type_label(:probe), do: "Probe"
  defp type_label(:spy), do: "Spy"
  defp type_label(:mock), do: "Mock"

  defp build_new_test(test_type) do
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
  end

  defp build_return_path(%{"return_to" => return_to}) when is_binary(return_to), do: return_to

  defp build_return_path(params) do
    filter_params = Map.delete(params, "type")

    if map_size(filter_params) > 0 do
      "/tests?" <> SafeParams.encode_query(filter_params)
    else
      nil
    end
  end

  @impl true
  def handle_event("reorder_group_keys", params, socket) do
    component_id = "tests-list-tab-#{socket.assigns.active_tab}"
    send_update(TestsListTab, id: component_id, reorder_group_keys: params)
    {:noreply, socket}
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

  @palette_events ~w[select_tab palette_set_time_range]

  def handle_event("palette_set_time_range", %{"time_range" => value}, socket) do
    if socket.assigns.active_tab == "executions" do
      time_range =
        case value do
          "custom" ->
            :custom

          v ->
            case Integer.parse(v) do
              {n, ""} -> n
              _ -> nil
            end
        end

      send_update(ExecutionsTab, id: "executions-tab", set_time_range: time_range)
    end

    {:noreply, socket}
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
          # Update ETS for runtime toggle without recompile
          TestsRuntime.set_test_enabled(tenant_id, test_id, updated_test.enabled)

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

  def handle_event("close_history", _, socket) do
    {:noreply, push_navigate(socket, to: get_return_path(socket))}
  end

  # Note: "check_for_updates" event removed - now handled by TestsListTab component's "check_staleness" event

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
        case Ash.get(HttpExchange, candidate.exchange_id, tenant: tenant_id, actor: current_user) do
          {:ok, exchange} ->
            # Add computed status code values to candidate map
            candidate
            |> Map.put(:status_code_old, test.status_code)
            |> Map.put(:status_code_new, exchange.status_code)

          {:error, error} ->
            # Exchange not found, just show "Changed" without values
            Logger.warning(
              "Exchange not found for candidate diff #{candidate.exchange_id}: #{inspect(error)}"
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
    if staleness_blocked?("apply_update (candidate_id=#{candidate_id})") do
      {:noreply, notify_error(socket, "Test staleness updates are not available")}
    else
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
  end

  def handle_event(
        "dismiss_update",
        %{"candidate-id" => candidate_id, "test-id" => test_id},
        socket
      ) do
    if staleness_blocked?("dismiss_update (candidate_id=#{candidate_id})") do
      {:noreply, notify_error(socket, "Test staleness updates are not available")}
    else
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
  end

  def handle_event(
        "apply_body_only",
        %{"candidate-id" => candidate_id, "test-id" => test_id},
        socket
      ) do
    if staleness_blocked?("apply_body_only (candidate_id=#{candidate_id})") do
      {:noreply, notify_error(socket, "Test staleness updates are not available")}
    else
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
  end

  def handle_event(
        "apply_headers_only",
        %{"candidate-id" => candidate_id, "test-id" => test_id},
        socket
      ) do
    if staleness_blocked?("apply_headers_only (candidate_id=#{candidate_id})") do
      {:noreply, notify_error(socket, "Test staleness updates are not available")}
    else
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
    if staleness_blocked?("apply_status_code (test_id=#{test_id})") do
      {:noreply, notify_error(socket, "Test staleness updates are not available")}
    else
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
    updating? = selected_test && Map.has_key?(selected_test, :id)

    # Prepare test params
    test_params = prepare_test_params(test_params)

    result =
      if updating? do
        # For update, don't include tenant_id in params
        Test.update(selected_test.id, test_params, actor: current_user, tenant: tenant_id)
      else
        # For create, include tenant_id in params
        Test.create(Map.put(test_params, :tenant_id, tenant_id),
          actor: current_user,
          tenant: tenant_id
        )
      end

    case result do
      {:ok, _test} ->
        return_path = get_return_path(socket)

        socket =
          socket
          |> notify_success(if(updating?, do: "Test updated", else: "Test created"))
          |> assign(:show_editor, false)
          |> assign(:selected_test, nil)
          |> load_tests()
          |> push_navigate(to: return_path)

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to save test: #{inspect(error)}")
        socket = notify_error(socket, "Failed to save test: #{format_ash_error(error)}")
        {:noreply, socket}
    end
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

  # Test Compilation Event Handlers

  def handle_event("compile_mocks", _params, socket) do
    if ReactiveProxy.Licensing.feature_enabled?(:compiled_rules) do
      tenant_id = socket.assigns.tenant_id
      current_user = socket.assigns.current_user

      socket = assign(socket, :compiling, true)
      liveview_pid = self()

      Task.start(fn ->
        result = do_compile_tests(tenant_id, :mock, current_user)
        send(liveview_pid, {:compilation_complete, result})
      end)

      {:noreply, socket}
    else
      {:noreply, notify_error(socket, "Compilation requires a PRO license")}
    end
  end

  def handle_event("compile_spies", _params, socket) do
    if ReactiveProxy.Licensing.feature_enabled?(:compiled_rules) do
      tenant_id = socket.assigns.tenant_id
      current_user = socket.assigns.current_user

      socket = assign(socket, :compiling, true)
      liveview_pid = self()

      Task.start(fn ->
        result = do_compile_tests(tenant_id, :spy, current_user)
        send(liveview_pid, {:compilation_complete, result})
      end)

      {:noreply, socket}
    else
      {:noreply, notify_error(socket, "Compilation requires a PRO license")}
    end
  end

  def handle_event("toggle_compiled_enabled", _params, socket) do
    tenant_id = socket.assigns.tenant_id
    current_status = socket.assigns.compilation_status
    current_enabled = (current_status && current_status.compiled_enabled) || false
    new_enabled = !current_enabled

    # Only ENABLING compiled tests is licensed — disabling reverts to the free
    # interpreted mode and must stay possible after a license lapse.
    if not new_enabled or ReactiveProxy.Licensing.feature_enabled?(:compiled_rules) do
      case TestsStorage.set_compiled_enabled(tenant_id, new_enabled) do
        {:ok, status} ->
          socket =
            socket
            |> assign(:compilation_status, status)
            |> notify_success(
              if(new_enabled, do: "Compiled tests enabled", else: "Compiled tests disabled")
            )

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to toggle compiled_enabled: #{inspect(error)}")
          {:noreply, notify_error(socket, "Failed to toggle compilation")}
      end
    else
      {:noreply, notify_error(socket, "Compilation requires a PRO license")}
    end
  end

  def handle_event("select_version", %{"version" => version_str}, socket) do
    # Just update UI state - doesn't activate the version
    selected_version =
      case version_str do
        "" -> nil
        nil -> nil
        v when is_binary(v) and v != "" -> String.to_integer(v)
      end

    {:noreply, assign(socket, :selected_version, selected_version)}
  end

  def handle_event("set_active_version", %{"version" => version_str}, socket) do
    tenant_id = socket.assigns.tenant_id
    test_type = get_test_type_from_tab(socket.assigns.active_tab)
    version = parse_version(version_str)

    maybe_load_module(tenant_id, test_type, version)
    handle_set_active_version_result(socket, tenant_id, test_type, version)
  end

  def handle_event("delete_version", %{"version" => version_str}, socket) do
    tenant_id = socket.assigns.tenant_id
    active_tab = socket.assigns.active_tab
    test_type = get_test_type_from_tab(active_tab)
    version = String.to_integer(version_str)

    # If deleting the active version, switch to interpreted mode first
    if socket.assigns.active_version == version do
      TestsStorage.set_active_version_by_type(tenant_id, test_type, nil)
    end

    case TestsStorage.delete_version_by_type(tenant_id, version, test_type) do
      :ok ->
        socket =
          socket
          |> load_compilation_status()
          |> notify_success("#{test_type} version #{version} deleted successfully")

        {:noreply, socket}

      {:error, reason} ->
        Logger.error("Failed to delete #{test_type} version #{version}: #{inspect(reason)}")
        {:noreply, notify_error(socket, "Failed to delete version #{version}")}
    end
  end

  def handle_event("download_source", %{"version" => version_str}, socket) do
    tenant_id = socket.assigns.tenant_id
    active_tab = socket.assigns.active_tab
    test_type = get_test_type_from_tab(active_tab)
    version = String.to_integer(version_str)

    case TestsStorage.get_module_by_type(tenant_id, version, test_type) do
      {:ok, module_data} when not is_nil(module_data.source_code) ->
        # Create filename with tenant, type, and version info
        clean_tenant_id = String.slice(tenant_id, 0..7)
        filename = "compiled_#{test_type}s_#{clean_tenant_id}_v#{version}.ex"

        # Send the source code as a download (encode in base64)
        socket =
          socket
          |> push_event("download", %{
            filename: filename,
            content: Base.encode64(module_data.source_code),
            content_type: "text/x-elixir"
          })
          |> notify_info("Downloading #{test_type} source for version #{version}")

        {:noreply, socket}

      {:ok, _} ->
        {:noreply, notify_error(socket, "Source code not available for version #{version}")}

      {:error, _reason} ->
        {:noreply, notify_error(socket, "Failed to retrieve source for version #{version}")}
    end
  end

  def handle_event("client_expanded_row", %{"id" => id}, socket) do
    # Handle expand from client-side (RowExpander hook)
    # Forward to appropriate component based on active tab
    active_tab = socket.assigns.active_tab

    cond do
      active_tab == "scenarios" ->
        Logger.debug(
          "[Tests] Forwarding client_expanded_row to ScenariosTab for scenario_id: #{id}"
        )

        send_update(ScenariosTab, id: "scenarios-tab", expanded_row_id: id, action: :expand)
        {:noreply, socket}

      active_tab in ["mocks", "spies", "probes"] ->
        # Forward to TestsListTab component
        Logger.debug("[Tests] Forwarding client_expanded_row to TestsListTab for test_id: #{id}")
        component_id = "tests-list-tab-#{active_tab}"
        send_update(TestsListTab, id: component_id, expanded_row_id: id, action: :expand)
        {:noreply, socket}

      true ->
        # Fallback: do nothing for other tabs (executions tab doesn't use RowExpander)
        {:noreply, socket}
    end
  end

  def handle_event("client_collapsed_row", %{"id" => id}, socket) do
    # Handle collapse from client-side (RowExpander hook)
    # Forward to appropriate component based on active tab
    active_tab = socket.assigns.active_tab

    cond do
      active_tab == "scenarios" ->
        Logger.debug(
          "[Tests] Forwarding client_collapsed_row to ScenariosTab for scenario_id: #{id}"
        )

        send_update(ScenariosTab, id: "scenarios-tab", collapsed_row_id: id, action: :collapse)
        {:noreply, socket}

      active_tab in ["mocks", "spies", "probes"] ->
        # Forward to TestsListTab component
        Logger.debug("[Tests] Forwarding client_collapsed_row to TestsListTab for test_id: #{id}")
        component_id = "tests-list-tab-#{active_tab}"
        send_update(TestsListTab, id: component_id, collapsed_row_id: id, action: :collapse)
        {:noreply, socket}

      true ->
        # Fallback: do nothing for other tabs
        {:noreply, socket}
    end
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

        {:error, error} ->
          Logger.warning("Failed to reload test for stream update #{test_id}: #{inspect(error)}")
          socket
      end

    {:noreply, socket}
  end

  def handle_event("run_gc", _params, socket) do
    :erlang.garbage_collect(self())
    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # Helpers for set_active_version
  defp parse_version(""), do: nil
  defp parse_version("nil"), do: nil
  defp parse_version(v), do: String.to_integer(v)

  defp maybe_load_module(_tenant_id, _test_type, nil), do: :ok

  defp maybe_load_module(tenant_id, test_type, version) do
    case TestsRuntime.load_module(tenant_id, test_type, version) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Failed to load compiled #{test_type} module: #{inspect(error)}")
    end
  end

  defp handle_set_active_version_result(socket, tenant_id, test_type, version) do
    case TestsStorage.set_active_version_by_type(tenant_id, test_type, version) do
      {:ok, _status} ->
        message = version_set_message(test_type, version)
        socket = socket |> load_compilation_status() |> notify_success(message)
        {:noreply, socket}

      {:error, :not_found} ->
        {:noreply, notify_error(socket, "Compile #{test_type}s first")}

      {:error, error} ->
        Logger.error("Failed to set active #{test_type} version: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to set version")}
    end
  end

  defp version_set_message(test_type, nil), do: "Compiled #{test_type} tests deactivated"

  defp version_set_message(test_type, version),
    do: "Active #{test_type} version set to v#{version}"

  # True (after logging) when the licensed :test_staleness feature is off.
  # Predicate form so the staleness handlers keep their deny branch first
  # without a negated if-else condition.
  defp staleness_blocked?(context) do
    if ReactiveProxy.Licensing.feature_enabled?(:test_staleness) do
      false
    else
      Logger.warning("[TestsLive] #{context} blocked: :test_staleness feature not licensed")
      true
    end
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
      {:ok, test} ->
        {:ok, test}

      {:error, error} ->
        Logger.warning("Test not found in stream #{test_id}: #{inspect(error)}")
        :not_found
    end
  end

  defp run_probe_task(test_id, tenant_id, current_user, liveview_pid) do
    case Ash.get(Test, test_id, actor: current_user, tenant: tenant_id) do
      {:ok, test} ->
        execute_probe_and_notify(test, test_id, tenant_id, current_user, liveview_pid)

      {:error, error} ->
        Logger.warning("Failed to run probe - test not found #{test_id}: #{inspect(error)}")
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

    return_path = get_return_path(socket)

    socket =
      socket
      |> notify_success(message)
      |> assign(:show_editor, false)
      |> assign(:selected_test, nil)
      |> load_tests()
      |> push_navigate(to: return_path)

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

  # PubSub handler for staleness check from TestStalenessChecker worker
  # Note: This handles background/automated staleness checks and real-time updates from other sources.
  # User-initiated staleness checks go through {:tests_list_staleness_check_complete, ...} which shows notifications.
  def handle_info({:staleness_check_complete, test_id, result}, socket) do
    Logger.info("[Tests] PubSub staleness check complete for test #{test_id}: #{inspect(result)}")

    # Forward to TestsListTab component if we're on the mocks tab
    # The component manages the :tests stream, not the parent LiveView
    active_tab = socket.assigns.active_tab

    if active_tab == "mocks" do
      component_id = "tests-list-tab-#{active_tab}"

      send_update(TestsListTab,
        id: component_id,
        staleness_check_complete: %{test_id: test_id, result: result}
      )
    end

    {:noreply, socket}
  end

  def handle_info({:test_execution, test_id, execution_result}, socket) do
    # Forward to TestsListTab component if we're on a test tab
    # The component manages the :tests stream, not the parent LiveView
    active_tab = socket.assigns.active_tab

    if active_tab in ["mocks", "spies", "probes"] do
      component_id = "tests-list-tab-#{active_tab}"

      send_update(TestsListTab,
        id: component_id,
        test_execution: %{test_id: test_id, execution_result: execution_result}
      )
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

  # Handle ExecutionsTab URL param updates
  def handle_info({:executions_tab, {:update_url_params, exec_params}}, socket) do
    # Merge execution params with existing URL params
    url_params =
      socket.assigns.url_params
      |> Map.drop([
        "tests_result",
        "tests_type",
        "tests_exec_name",
        "time_range",
        "date_from",
        "date_to"
      ])
      |> Map.merge(exec_params)

    path = "/tests?" <> SafeParams.encode_query(url_params)
    {:noreply, push_patch(socket, to: path, replace: true)}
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

  def handle_info({:version_restored, _resource_id}, socket) do
    {:noreply, put_flash(socket, :info, "Version restored successfully")}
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

  def handle_info({:tests_list_tab_navigate, {:history, test_id}}, socket) do
    url_params = socket.assigns.url_params || %{}

    {:noreply,
     push_navigate(socket, to: ~p"/tests/#{test_id}/history?#{Map.delete(url_params, "id")}")}
  end

  # Handle TestsListTab filter changes
  def handle_info({:tests_list_tab_filters_changed, filters}, socket) do
    path = build_tests_url(socket.assigns.url_params, socket.assigns.active_tab, filters)
    {:noreply, push_patch(socket, to: path, replace: true)}
  end

  # Handle TestsListTab view mode change (table/labels)
  def handle_info({:tests_list_tab_view_mode_changed, view_mode}, socket) do
    url_params =
      Map.put(socket.assigns.url_params, "tests_view", to_string(view_mode))

    current_uri = build_current_uri(url_params)

    socket =
      socket
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)

    {:noreply, push_patch(socket, to: current_uri, replace: true)}
  end

  # Handle TestsListTab group-by keys change.
  # Uses a `none` sentinel for "no grouping" so the choice survives bare nav
  # links (which would otherwise strip an empty-value query param).
  def handle_info({:tests_list_tab_group_by_changed, group_by_keys}, socket) do
    group_by_str =
      case group_by_keys do
        [] -> "none"
        keys -> Enum.join(keys, ",")
      end

    url_params = Map.put(socket.assigns.url_params, "tests_group_by", group_by_str)
    current_uri = build_current_uri(url_params)

    socket =
      socket
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)

    {:noreply, push_patch(socket, to: current_uri, replace: true)}
  end

  # Handle TestsListTab expanded nodes change
  def handle_info({:tests_list_tab_expanded_changed, labels_expanded}, socket) do
    expanded_str = labels_expanded |> MapSet.to_list() |> Enum.join(",")

    url_params =
      if expanded_str == "" do
        Map.delete(socket.assigns.url_params, "tests_expanded")
      else
        Map.put(socket.assigns.url_params, "tests_expanded", expanded_str)
      end

    current_uri = build_current_uri(url_params)

    socket =
      socket
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)

    {:noreply, push_patch(socket, to: current_uri, replace: true)}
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
    # Just forward to component - the old {:staleness_check_complete, ...} handler
    # will also be triggered and handles the notification
    send_update(TestsListTab,
      id: component_id,
      staleness_check_complete: %{test_id: test_id, result: result}
    )

    # Notify based on result
    socket =
      cond do
        not Map.get(result, :test_found, true) ->
          notify_error(socket, "Test not found or not a mock type")

        Map.get(result, :error, false) ->
          notify_error(socket, "An error occurred while checking for updates")

        Map.get(result, :candidates_created, 0) > 0 ->
          notify_success(socket, "Found #{result.candidates_created} update(s) for this test")

        true ->
          notify_info(socket, "No updates found")
      end

    {:noreply, socket}
  end

  # Node-level (tree group) staleness batch: per-test progress — update the row,
  # but do NOT flash per test (the batch completion flashes once).
  def handle_info({:tests_list_node_staleness_progress, component_id, test_id, result}, socket) do
    send_update(TestsListTab,
      id: component_id,
      staleness_check_complete: %{test_id: test_id, result: result}
    )

    {:noreply, socket}
  end

  # Node-level staleness batch finished: clear the node spinner and flash one summary.
  def handle_info({:tests_list_node_staleness_complete, component_id, path, summary}, socket) do
    send_update(TestsListTab,
      id: component_id,
      node_staleness_complete: %{path: path, summary: summary}
    )

    %{checked: checked, updates_found: updates, errors: errors} = summary

    socket =
      cond do
        errors > 0 ->
          notify_error(socket, "Checked #{checked} tests, #{updates} update(s), #{errors} failed")

        updates > 0 ->
          notify_success(socket, "Checked #{checked} tests, found #{updates} update(s)")

        true ->
          notify_info(socket, "Checked #{checked} tests - no updates found")
      end

    {:noreply, socket}
  end

  # Node-level bulk enable/disable/delete finished.
  def handle_info(
        {:tests_list_node_bulk_complete, component_id, path, action,
         %{total: total, errors: errors}},
        socket
      ) do
    send_update(TestsListTab,
      id: component_id,
      node_bulk_complete: %{path: path, action: action, total: total, errors: errors}
    )

    socket =
      if errors > 0 do
        verb =
          case action do
            :enable -> "enable"
            :disable -> "disable"
            :delete -> "delete"
          end

        notify_error(socket, "#{errors} of #{total} tests failed to #{verb}")
      else
        past =
          case action do
            :enable -> "Enabled"
            :disable -> "Disabled"
            :delete -> "Deleted"
          end

        notify_success(socket, "#{past} #{total} tests")
      end

    {:noreply, socket}
  end

  # Memory monitoring - don't reschedule if tab is hidden (allows hibernation)
  @impl true
  def handle_info(:update_memory, socket) do
    unless socket.assigns.tab_hidden do
      Process.send_after(self(), :update_memory, @memory_check_interval)
    end

    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # Compilation completion handler
  @impl true
  def handle_info({:compilation_complete, result}, socket) do
    socket = assign(socket, :compiling, false)

    socket =
      case result do
        {:ok, compilation_result} ->
          test_type = compilation_result.metadata.test_type
          type_label = if test_type == :mock, do: "Mocks", else: "Spies"

          socket
          |> load_compilation_status()
          |> notify_success(
            "#{type_label} compiled! Version #{compilation_result.metadata.version} " <>
              "(#{compilation_result.metadata.tests_count} tests)"
          )

        {:error, :no_tests} ->
          notify_warning(socket, "No tests to compile")

        {:error, {:no_tests, type_label}} ->
          notify_warning(socket, "No #{type_label} to compile")

        {:error, error} ->
          Logger.error("Compilation failed: #{inspect(error)}")
          notify_error(socket, "Compilation failed: #{inspect(error)}")
      end

    {:noreply, socket}
  end

  # Batched test executions from StreamBuffer - forward to the Executions tab
  def handle_info({:stream_batch, stream_type, batch}, socket) do
    if StreamTypes.extract_base_type(stream_type) == :test_executions and
         socket.assigns.active_tab == "executions" do
      send_update(ExecutionsTab, id: "executions-tab", execution_batch: batch)
    end

    {:noreply, socket}
  end

  # Pause/resume from the Executions tab - sync the shared `paused` URL param;
  # handle_params then applies the StreamBuffer pause state.
  def handle_info({:test_executions_pause_changed, paused}, socket) do
    url_params = Map.put(socket.assigns.url_params, "paused", to_string(paused))

    {:noreply, push_patch(socket, to: build_current_uri(url_params), replace: true)}
  end

  # Catch-all for unexpected messages - helps diagnose wake-up issues
  def handle_info(unexpected_msg, socket) do
    Logger.error(
      "[TestsLive] Received unexpected message: #{inspect(unexpected_msg, limit: 200)}"
    )

    {:noreply, socket}
  end

  # Private functions

  # Compile tests for a tenant (runs in Task)
  # test_type must be :mock or :spy
  # Note: Compiles ALL tests (enabled and disabled) - enabled state is checked at runtime
  defp do_compile_tests(tenant_id, test_type, current_user) when test_type in [:mock, :spy] do
    # Get ALL tests for the tenant (enabled and disabled)
    all_tests =
      Test
      |> Ash.Query.for_read(:list_by_priority, %{}, actor: current_user)
      |> Ash.read!(tenant: tenant_id)

    # Filter by test type
    filtered_tests = Enum.filter(all_tests, &(&1.type == test_type))

    tests =
      filtered_tests
      |> Enum.map(fn test ->
        %{
          "id" => test.id,
          "name" => test.name,
          "type" => to_string(test.type),
          "enabled" => test.enabled,
          "priority" => test.priority,
          "conditions" => test.conditions || %{},
          "assertions" => test.assertions || %{},
          "status_code" => test.status_code,
          "response_headers" => test.response_headers || %{},
          "response_text_body" => test.response_text_body,
          "response_binary_body" => test.response_binary_body,
          "response_delay_ms" => test.response_delay_ms || 0,
          "response_content_type" => test.response_content_type,
          "updated_at" => test.updated_at
        }
      end)

    type_label = "#{test_type}s"

    if tests == [] do
      {:error, {:no_tests, type_label}}
    else
      case TestsCompiler.compile_and_store(tenant_id, tests, test_type: test_type) do
        {:ok, result} ->
          # Don't auto-activate - user must explicitly click "Activate"
          {:ok, result}

        {:error, error} ->
          {:error, error}
      end
    end
  end

  # Load compilation status for the tenant
  defp load_compilation_status(socket) do
    tenant_id = socket.assigns.tenant_id
    active_tab = socket.assigns[:active_tab] || "mocks_spies"
    test_type = get_test_type_from_tab(active_tab)

    case TestsStorage.get_compilation_status(tenant_id) do
      {:ok, status} ->
        # Get versions for current test type from the new maps
        available_versions_by_type = status.available_versions_by_type || %{}
        active_versions = status.active_versions || %{}

        type_key = to_string(test_type)
        current_available = Map.get(available_versions_by_type, type_key, [])
        current_active = Map.get(active_versions, type_key)

        socket
        |> assign(:compilation_status, status)
        |> assign(:available_versions, current_available)
        |> assign(:active_version, current_active)
        |> assign(:selected_version, current_active)

      {:error, :not_found} ->
        socket
        |> assign(:compilation_status, nil)
        |> assign(:available_versions, [])
        |> assign(:active_version, nil)
        |> assign(:selected_version, nil)

      {:error, error} ->
        Logger.error("Failed to load compilation status: #{inspect(error)}")

        socket
        |> assign(:compilation_status, nil)
        |> assign(:available_versions, [])
        |> assign(:active_version, nil)
        |> assign(:selected_version, nil)
    end
  end

  defp get_test_type_from_tab(tab) do
    case tab do
      "mocks_spies" -> :mock
      "mocks" -> :mock
      "spies" -> :spy
      _ -> :mock
    end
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

  defp line_class(:added), do: "text-blue-400 bg-blue-900/20"
  defp line_class(:removed), do: "text-red-400 bg-red-900/20"
  defp line_class(:separator), do: "text-gray-600"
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
    tab_config = Enum.find(@all_tabs, fn t -> t.id == active_tab end)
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

  defp maybe_filter_by_tab_type(query, types) when is_list(types) do
    Ash.Query.filter(query, type in ^types)
  end

  defp maybe_filter_by_tab_type(query, type) when is_atom(type) do
    Ash.Query.filter(query, type == ^type)
  end

  # Handle tenant change from URL parameter (per-tab tenant support)
  defp maybe_handle_tenant_change(socket, params) do
    new_tenant_id = Map.get(params, "tenant_id")
    current_tenant_id = socket.assigns[:tenant_id]

    cond do
      is_nil(new_tenant_id) or new_tenant_id == "" ->
        socket

      new_tenant_id == current_tenant_id ->
        socket

      true ->
        user = socket.assigns.current_user

        case ReactiveProxyWeb.LiveUserAuth.resolve_tenant_from_params(params, user) do
          {:ok, tenant} ->
            Logger.info("[TestsLive] Switching tenant from #{current_tenant_id} to #{tenant.id}")

            # Unsubscribe from old tenant and subscribe to new one
            if connected?(socket) and current_tenant_id do
              Phoenix.PubSub.unsubscribe(
                ReactiveProxy.PubSub,
                "tenant:#{current_tenant_id}:tests"
              )

              Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "tenant:#{tenant.id}:tests")
            end

            socket
            |> assign(:tenant_id, tenant.id)
            |> assign(:current_tenant, tenant)
            |> assign(
              :current_user,
              %{user | current_tenant: tenant, current_tenant_id: tenant.id}
            )
            |> load_compilation_status()

          {:error, _reason} ->
            socket
        end
    end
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
    |> Map.update("priority", 100, &parse_int_param(&1, 100))
    |> Map.update("status_code", 200, &parse_int_param(&1, 200))
    |> Map.update("response_delay_ms", 0, &parse_int_param(&1, 0))
    |> decode_json_fields()
  end

  defp parse_int_param(value, _default) when is_integer(value), do: value

  defp parse_int_param(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> default
    end
  end

  defp parse_int_param(_value, default), do: default

  defp format_ash_error(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, ", ", fn
      %{field: field, message: message} when not is_nil(field) -> "#{field}: #{message}"
      %{message: message} -> message
      err -> inspect(err)
    end)
  end

  defp format_ash_error(%Ash.Error.Forbidden{}), do: "not authorized"
  defp format_ash_error(error) when is_binary(error), do: error
  defp format_ash_error(error) when is_exception(error), do: Exception.message(error)
  defp format_ash_error(error), do: inspect(error)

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

  @doc """
  Formats a datetime as a relative time string (e.g., "2 minutes ago").
  """
  def format_relative_time(nil), do: ""

  def format_relative_time(%DateTime{} = datetime) do
    now = DateTime.utc_now()
    diff_seconds = DateTime.diff(now, datetime, :second)

    cond do
      diff_seconds < 60 -> "just now"
      diff_seconds < 3600 -> "#{div(diff_seconds, 60)}m ago"
      diff_seconds < 86_400 -> "#{div(diff_seconds, 3600)}h ago"
      diff_seconds < 604_800 -> "#{div(diff_seconds, 86_400)}d ago"
      true -> Calendar.strftime(datetime, "%Y-%m-%d")
    end
  end

  def format_relative_time(_), do: ""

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
      |> maybe_put_filter("tests_type", filters["type"], "all")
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

  defp get_memory do
    {:memory, memory} = Process.info(self(), :memory)
    memory
  end

  defp format_memory(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_memory(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_memory(bytes), do: "#{Float.round(bytes / 1_048_576, 2)} MB"
end
