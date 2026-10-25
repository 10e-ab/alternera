defmodule ReactiveProxyWeb.TestsLive do
  @moduledoc """
  LiveView for managing tests (mocks and assertions).
  """

  use ReactiveProxyWeb, :live_view
  use ReactiveProxyWeb.PaletteAction
  require Logger
  require Ash.Query
  import ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxy.Accounts.TenantRole
  alias ReactiveProxy.Features
  alias ReactiveProxy.MaskingAccess
  alias ReactiveProxy.Matching
  alias ReactiveProxy.Pipelines.Calculations.NeedsRecompile
  alias ReactiveProxy.Policies.SuperAdminCheck
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Proxy.TrafficQuery
  alias ReactiveProxy.StreamTypes
  alias ReactiveProxy.Testing.ProbeExecutor
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution
  alias ReactiveProxy.Testing.TestFromExchange
  alias ReactiveProxy.Testing.{TestsCompiler, TestsRuntime, TestsStorage}
  alias ReactiveProxyWeb.{JsonFormatter, XmlFormatter}
  alias ReactiveProxyWeb.Live.Hooks.VisibilityHook
  alias ReactiveProxyWeb.Live.Shared.CompiledVersions
  alias ReactiveProxyWeb.Live.Shared.ExpansionIds
  alias ReactiveProxyWeb.Live.Shared.FrozenWindow
  alias ReactiveProxyWeb.Live.Shared.ModalEditorNav
  alias ReactiveProxyWeb.Live.Shared.ViewerModalParam
  alias ReactiveProxyWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias ReactiveProxyWeb.Tests.ExecutionsTab
  alias ReactiveProxyWeb.Tests.ScenariosTab
  alias ReactiveProxyWeb.Tests.TestsListTab
  alias ReactiveProxyWeb.TestWriteAccess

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

  @unlicensed_compile_message "Compiled mocks and spies are not covered by the current licence. " <>
                                "Only None (Interpreted) can be activated."

  # Tabs rendered by TestsListTab. These are the ids from @all_tabs — the list
  # used to read ["mocks", "spies", ...], names that no longer exist, so every
  # message guarded by it silently went nowhere.
  @tests_list_tabs ["mocks_spies", "probes"]

  # Executions arrive one PubSub message per served mock. A busy tenant can
  # produce thousands a second, and each one costs a test reload, so they are
  # coalesced per test id and flushed on this interval.
  @test_execution_flush_ms 400

  @doc """
  What the assistant sidebar is told is selected here (spec 057, FR-014):
  the tests tab, the test open in it, and the item open in a test review
  (`{:assistant_review_item, item}` from the list tab). Read by
  `ReactiveProxyWeb.Live.Hooks.AssistantHook.page_context/1` at send time.
  """
  def assistant_page_context(assigns) do
    test_id =
      case assigns[:selected_test] do
        %{id: id} -> id
        _ -> nil
      end

    [
      page: :tests,
      tab: assigns[:active_tab],
      test_id: test_id,
      review_item: assigns[:assistant_review_item]
    ]
  end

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

        # Every committed test write in the tenant, for the live list (spec 061).
        if tenant_id, do: Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "tests:#{tenant_id}")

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
      # Whether the viewer may see the stored values of the tenant's tests.
      # Read here and when the tenant changes; what needs it to be current
      # (the compiled source download) reads it again. Both checks answer
      # from the memberships the mount resolved the tenant from.
      |> assign(
        :masking_permitted,
        MaskingAccess.unmasked?(current_user, tenant_id, socket.assigns[:mount_memberships])
      )
      |> assign_test_write_access(socket.assigns[:mount_memberships])
      |> assign_tenant_admin(socket.assigns[:mount_memberships])
      # The write access above was read for this mount; the `:new` action of
      # the `handle_params/3` that follows takes it rather than read it again.
      |> assign(:write_access_fresh, true)
      # Filter state - used for URL param handling, passed to TestsListTab
      |> assign(:filters, initial_filters)
      |> assign(:active_filter_count, 0)
      |> assign(:filters_collapsed, false)
      # Editor modal state - managed by parent
      |> assign(:show_editor, false)
      # The open editor's editing session (feature 055): whether its draft
      # has unsaved changes, whether it only reads or watches, and whether
      # Close is asking first.
      |> assign(:editor_dirty, false)
      |> assign(:editor_watching, false)
      |> assign(:editor_session, nil)
      |> assign(:editor_close_warning, false)
      |> assign(:show_history_modal, false)
      |> assign(:selected_test, nil)
      |> assign(:assistant_review_item, nil)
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
      # Live execution counters, coalesced before reaching TestsListTab
      |> assign(:pending_execution_test_ids, %{})
      |> assign(:test_execution_flush_scheduled, false)
      # Compilation state - used by compilation controls in parent template
      |> assign(:compilation_status, nil)
      |> assign(:compiling, false)
      |> assign(:compiled_tests_licensed, compiled_tests_licensed?())
      |> assign(:available_versions_by_type, %{mock: [], spy: []})
      |> assign(:active_versions, %{mock: nil, spy: nil})
      |> assign(:selected_versions, %{mock: nil, spy: nil})
      |> assign(:version_names_by_type, %{mock: %{}, spy: %{}})
      # Compile-options modal state
      |> assign(:show_compile_modal, false)
      |> assign(:compile_modal_type, nil)
      |> assign(:compile_modal_tests, [])
      |> assign(:compile_duplicate_groups, [])
      |> assign(:compile_selected_ids, MapSet.new())
      |> assign(:compile_test_filter, "")
      |> assign(:compile_form, new_compile_form())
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
      |> assign(:active_filter_count, active_filter_count)
      |> assign(:filters_collapsed, filters_collapsed)
      |> assign(:scenarios_action, scenarios_action)

    socket =
      if tab_changed do
        sync_test_execution_streams(socket, active_tab)
      else
        socket
      end

    # Shared `paused_at` URL param (same key the monitor uses) is the source of
    # truth for the Executions tab pause state and its frozen query window.
    socket = sync_executions_pause(socket, FrozenWindow.parse(params))

    # Note: Tests are loaded by TestsListTab component, not here (avoids duplicate loading)

    socket =
      socket
      |> apply_action(socket.assigns.live_action, params)
      |> assign(:write_access_fresh, false)

    {:noreply, ModalEditorNav.release_session(socket, shown_editor_id(socket.assigns))}
  end

  # The editor component shown now (its live component id), nil when none.
  defp shown_editor_id(%{show_editor: true, selected_test: %{} = test}), do: editor_id(test)
  defp shown_editor_id(_assigns), do: nil

  # Another test's editor than the one shown (a patch from one test's
  # editor to another's): what the page knew of the last one's draft is not
  # this one's. The editor sends its own state once it joins.
  defp reset_editor_state(socket, test) do
    if shown_editor_id(socket.assigns) == editor_id(test) do
      socket
    else
      socket
      |> assign(:editor_dirty, false)
      |> assign(:editor_close_warning, false)
      |> assign(:editor_watching, false)
    end
  end

  # Apply a `paused_at` URL-param change: update StreamBuffer delivery and inform
  # the Executions tab component. On the very first handle_params the component
  # is not rendered yet — it initializes from the `initial_paused` prop instead
  # (hence the `previous != nil` guard).
  defp sync_executions_pause(socket, new_paused_at) do
    previous_paused = socket.assigns[:executions_paused]
    new_paused = FrozenWindow.paused?(new_paused_at)

    if previous_paused == new_paused and socket.assigns[:executions_paused_at] == new_paused_at do
      socket
    else
      if connected?(socket) and socket.assigns.tenant_id do
        ReactiveProxy.StreamBuffer.update_pause_state(
          self(),
          test_executions_stream(socket.assigns.tenant_id),
          new_paused
        )
      end

      if previous_paused != nil and socket.assigns.active_tab == "executions" do
        send_update(ExecutionsTab,
          id: "executions-tab",
          set_paused: new_paused,
          paused_at: new_paused_at
        )
      end

      socket
      |> assign(:executions_paused, new_paused)
      |> assign(:executions_paused_at, new_paused_at)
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
        |> reset_editor_state(test)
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

  # Creating a test needs the tenant admin or test admin role. The editor is
  # refused before it opens, so nobody fills in a form the save then refuses.
  # The role is read here rather than taken from the assigns: the monitor and
  # the search page navigate to this route, and a role can change while a
  # page is open. The one exception is the call straight after mount, whose
  # assigns were read moments ago (`:write_access_fresh`).
  defp apply_action(socket, :new, params) do
    socket =
      if socket.assigns[:write_access_fresh],
        do: socket,
        else: assign_test_write_access(socket)

    case socket.assigns.test_write_access do
      :granted ->
        open_new_test(socket, params)

      access ->
        %{current_user: user, tenant_id: tenant_id} = socket.assigns
        TestWriteAccess.log_refusal("TestsLive /tests/new", user, tenant_id, access)

        socket
        |> put_flash(:error, TestWriteAccess.refusal_message(access, "create tests"))
        |> push_navigate(to: ~p"/tests")
    end
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:page_title, "Tests")
    |> assign(:selected_test, nil)
    |> assign(:show_editor, false)
    |> assign(:return_to, nil)
  end

  defp open_new_test(socket, params) do
    case parse_test_type(params["type"]) do
      :probe ->
        if ReactiveProxy.Features.probes_enabled?() do
          open_new_test_editor(socket, params, :probe)
        else
          # The Probes tab and every "Create Probe" button are hidden with the
          # flag off; a hand-typed `?type=probe` must not reach the editor.
          Logger.warning("[TestsLive] Refused new probe editor: probes feature is disabled")

          socket
          |> put_flash(:error, "Probes are not enabled")
          |> push_navigate(to: ~p"/tests")
        end

      test_type ->
        open_new_test_editor(socket, params, test_type)
    end
  end

  defp open_new_test_editor(socket, params, test_type) do
    return_to = build_return_path(params)
    {socket, selected_test} = new_test_for(socket, params, test_type)

    socket
    |> reset_editor_state(selected_test)
    |> assign(:page_title, "New #{type_label(test_type)}")
    |> assign(:selected_test, selected_test)
    |> assign(:show_editor, true)
    |> assign(:return_to, return_to)
  end

  # A blank test, or one seeded from a recorded exchange when the monitor or
  # Search sent the operator here through "Create Mock/Spy/Probe".
  #
  # Seeding uses the same `TestFromExchange.params/4` as the JSON:API action and
  # the MCP tool, so the editor opens on exactly the test those two would have
  # written — the operator just gets to see and change it first. Nothing is
  # created until they save.
  defp new_test_for(socket, %{"from_exchange" => exchange_id}, test_type)
       when is_binary(exchange_id) and exchange_id != "" do
    case Ash.get(HttpExchange, exchange_id,
           actor: socket.assigns[:current_user],
           tenant: socket.assigns[:tenant_id]
         ) do
      # Feature 038: an aborted exchange is not what the endpoint serves.
      {:ok, %{termination: termination} = exchange} when not is_nil(termination) ->
        {put_flash(
           socket,
           :error,
           TestFromExchange.not_completed_message(exchange) <>
             ", so there is nothing to build a test from."
         ), build_new_test(test_type)}

      {:ok, %{status_code: nil}} ->
        {put_flash(
           socket,
           :error,
           "That request has no recorded response, so there is nothing to build a test from."
         ), build_new_test(test_type)}

      {:ok, exchange} when test_type == :mock ->
        if TestFromExchange.mockable_status?(exchange) do
          {socket, TestFromExchange.params(exchange, test_type, socket.assigns[:tenant_id])}
        else
          Logger.warning(
            "[TestsLive] Refused mock from exchange #{exchange_id}: " <>
              TestFromExchange.not_mockable_status_message(exchange)
          )

          {put_flash(
             socket,
             :error,
             TestFromExchange.not_mockable_status_message(exchange) <> "."
           ), build_new_test(test_type)}
        end

      {:ok, exchange} ->
        {socket, TestFromExchange.params(exchange, test_type, socket.assigns[:tenant_id])}

      {:error, error} ->
        Logger.error("[TestsLive] Failed to load exchange #{exchange_id}: #{inspect(error)}")
        {put_flash(socket, :error, "Request not found."), build_new_test(test_type)}
    end
  end

  defp new_test_for(socket, _params, test_type), do: {socket, build_new_test(test_type)}

  # Helper functions for apply_action
  defp parse_test_type("probe"), do: :probe
  defp parse_test_type("spy"), do: :spy
  defp parse_test_type(_), do: :mock

  defp type_label(:probe), do: "Probe"
  defp type_label(:spy), do: "Spy"
  defp type_label(:mock), do: "Mock"

  defp build_new_test(test_type) do
    # `request_headers`, `query_params` and `labels` are load-bearing, not
    # decoration: the editor's save handler reads all three straight off this
    # map, and map dot access on a missing key raises — so leaving them out
    # took the LiveView down on every save of a new test, before it ever
    # reached the database.
    base_test = %{
      type: test_type,
      enabled: true,
      priority: 100,
      conditions: %{},
      assertions: %{},
      request_headers: %{},
      query_params: %{},
      labels: %{},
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

  # The editor's place in the browser tab's modal stack (`reactive_modal`
  # `stack_key`): one entry per test; a new one is the one new test of the tab.
  defp test_editor_stack_key(%{id: id}) when is_binary(id), do: "test:" <> id
  defp test_editor_stack_key(_new), do: "test:new"

  defp test_editor_stack_title(%{id: id} = test) when is_binary(id),
    do: "Edit · " <> (Map.get(test, :name) || "test")

  defp test_editor_stack_title(_new), do: "New test"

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
      time_range = DatetimeHelpers.parse_time_range(value, 60)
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

  # A manual run sends the saved request with the bearer token of a matching
  # auth profile, so it needs the role that creates tests. The role is read
  # again here rather than taken from the assigns: it can change while the
  # page is open, and hiding the button stops nobody from pushing the event.
  def handle_event("run_probe", %{"test-id" => test_id}, socket) do
    # Prevent double-execution if already running this test
    running_tests = socket.assigns[:running_probes] || MapSet.new()
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    access = TestWriteAccess.check(current_user, tenant_id)

    cond do
      # The Run button is hidden with probes off; refuse a crafted event too.
      not ReactiveProxy.Features.probes_enabled?() ->
        Logger.warning("[TestsLive] Refused run_probe #{test_id}: probes feature is disabled")
        {:noreply, notify_error(socket, "Probes are not enabled")}

      not TestWriteAccess.granted?(access) ->
        {:noreply, refuse_test_write(socket, "run_probe", access, "run probes")}

      MapSet.member?(running_tests, test_id) ->
        {:noreply, notify_warning(socket, "Test is already running...")}

      true ->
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
            |> maybe_warn_static_compiled_version(tenant_id, updated_test.type)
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

  # Close, the modal's ✕, Escape and the backdrop. A draft with unsaved
  # changes is not closed at once: the action row says so in the page and
  # offers Keep editing, Discard and close, Close and keep the draft (a
  # saved test only) and Save and close (an in-page question: a browser
  # that suppresses dialogs answers `window.confirm` with false at once).
  # A member who only reads, or one who watches, has nothing of theirs to
  # lose and closes at once.
  def handle_event("close_editor", _, socket) do
    %{editor_dirty: dirty?, editor_watching: watching?} = socket.assigns

    if dirty? and not watching?,
      do: {:noreply, assign(socket, :editor_close_warning, true)},
      else: {:noreply, close_editor(socket)}
  end

  def handle_event("close_editor_stay", _params, socket),
    do: {:noreply, assign(socket, :editor_close_warning, false)}

  # The draft stays in the session (and on the list's badge).
  def handle_event("close_editor_keep", _params, socket), do: {:noreply, close_editor(socket)}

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

    # A create is refused here whatever the page rendered: hiding a control
    # stops nobody from pushing its event.
    access = if updating?, do: :granted, else: TestWriteAccess.check(current_user, tenant_id)

    if access == :granted do
      save_test(socket, selected_test, updating?, prepare_test_params(test_params))
    else
      {:noreply, refuse_test_create(socket, "save_test", access)}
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
    with_compiled_write(socket, "compile_mocks", fn -> open_compile_modal(socket, :mock) end)
  end

  def handle_event("compile_spies", _params, socket) do
    with_compiled_write(socket, "compile_spies", fn -> open_compile_modal(socket, :spy) end)
  end

  def handle_event("close_compile_modal", _params, socket) do
    {:noreply, reset_compile_modal(socket)}
  end

  def handle_event("validate_compile_options", %{"compile" => params}, socket) do
    # The filter input only renders in "Selected tests" scope, so fall back to
    # the current filter when the param is absent.
    filter = Map.get(params, "test_filter", socket.assigns.compile_test_filter)

    {:noreply,
     socket
     |> assign(:compile_form, to_form(params, as: :compile))
     |> assign(:compile_test_filter, filter)}
  end

  def handle_event("toggle_compile_test", %{"id" => test_id}, socket) do
    selected = socket.assigns.compile_selected_ids

    selected =
      if MapSet.member?(selected, test_id) do
        MapSet.delete(selected, test_id)
      else
        MapSet.put(selected, test_id)
      end

    {:noreply, assign(socket, :compile_selected_ids, selected)}
  end

  # Select all / none act on the currently VISIBLE (filtered) tests only —
  # selections of tests hidden by the filter are retained.
  def handle_event("compile_modal_select_all", _params, socket) do
    visible_ids = visible_compile_test_ids(socket)

    {:noreply,
     assign(
       socket,
       :compile_selected_ids,
       MapSet.union(socket.assigns.compile_selected_ids, visible_ids)
     )}
  end

  def handle_event("compile_modal_select_none", _params, socket) do
    visible_ids = visible_compile_test_ids(socket)

    {:noreply,
     assign(
       socket,
       :compile_selected_ids,
       MapSet.difference(socket.assigns.compile_selected_ids, visible_ids)
     )}
  end

  def handle_event("submit_compile", %{"compile" => params}, socket) do
    with_compiled_write(socket, "submit_compile", fn -> submit_compile(socket, params) end)
  end

  def handle_event("toggle_compiled_enabled", _params, socket) do
    with_compiled_write(socket, "toggle_compiled_enabled", fn ->
      toggle_compiled_enabled(socket)
    end)
  end

  def handle_event("select_version", %{"version" => version_str, "type" => type_str}, socket) do
    # Just update UI state - doesn't activate the version
    test_type = parse_test_type(type_str)
    selected_version = parse_version(version_str)

    selected_versions = Map.put(socket.assigns.selected_versions, test_type, selected_version)

    {:noreply, assign(socket, :selected_versions, selected_versions)}
  end

  def handle_event("set_active_version", %{"version" => version_str, "type" => type_str}, socket) do
    with_compiled_write(socket, "set_active_version", fn ->
      set_active_version(socket, parse_test_type(type_str), parse_version(version_str))
    end)
  end

  def handle_event("delete_version", %{"version" => version_str, "type" => type_str}, socket) do
    with_compiled_write(socket, "delete_version", fn ->
      if compiled_tests_licensed?() do
        delete_version(socket, parse_test_type(type_str), String.to_integer(version_str))
      else
        {:noreply, refuse_unlicensed(socket, "delete_version")}
      end
    end)
  end

  # The compiled source holds what the tests hold — response headers and
  # bodies, the values conditions match on — as code, where nothing can be
  # masked. It is for a viewer who may see those values; the button is not
  # sent to anyone else, and the permission is read again here.
  def handle_event("download_source", %{"version" => version_str, "type" => type_str}, socket) do
    user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    cond do
      not compiled_tests_licensed?() ->
        {:noreply, refuse_unlicensed(socket, "download_source")}

      not MaskingAccess.unmasked?(user, tenant_id) ->
        Logger.warning(
          "[TestsLive] Refused download_source: user #{inspect(user && Map.get(user, :id))} " <>
            "may not see unmasked data in tenant #{inspect(tenant_id)}"
        )

        {:noreply,
         socket
         |> assign(:masking_permitted, false)
         |> notify_error(
           "The compiled source holds the tests' stored values, which you are not " <>
             "allowed to see in this tenant"
         )}

      true ->
        download_compiled_source(
          socket,
          parse_test_type(type_str),
          String.to_integer(version_str)
        )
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

      active_tab in @tests_list_tabs ->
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

      active_tab in @tests_list_tabs ->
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

  # Helpers for set_active_version (test type strings are parsed by the shared
  # parse_test_type/1 helper defined above)
  defp parse_version(""), do: nil
  defp parse_version("nil"), do: nil
  defp parse_version(v), do: String.to_integer(v)

  defp download_compiled_source(socket, test_type, version) do
    tenant_id = socket.assigns.tenant_id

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

      {:error, reason} ->
        Logger.error(
          "Failed to retrieve #{test_type} source for version #{version} of tenant #{tenant_id}: #{inspect(reason)}"
        )

        {:noreply, notify_error(socket, "Failed to retrieve source for version #{version}")}
    end
  end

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

        socket =
          socket
          |> load_compilation_status(preserve_selections: true)
          |> notify_success(message)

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
  #
  # A save that keeps the editor open (feature 055, G2): the page holds the
  # stored test the editor now holds, so the editor keeps its state.
  @impl true
  # The tests list's execution modal (spec 066, `ViewerModalParam`):
  # `execution_id`. Opening adds a history entry; closing one the URL opened,
  # or a refused value, replaces it. Nothing changes when the URL already
  # says so (closing the failure review, which the URL never named).
  def handle_info({:viewer_modal, "execution_id" = param, outcome}, socket) do
    url_params = ViewerModalParam.next_params(socket.assigns.url_params, param, outcome)
    current_uri = build_current_uri(url_params)

    if current_uri == socket.assigns.current_uri do
      {:noreply, assign(socket, :url_params, url_params)}
    else
      {:noreply,
       socket
       |> assign(:url_params, url_params)
       |> assign(:current_uri, current_uri)
       |> push_patch(to: current_uri, replace: ViewerModalParam.replace?(outcome))}
    end
  end

  def handle_info({:test_saved, {:kept_open, test}}, socket) do
    {:noreply,
     socket
     |> notify_success("Test updated successfully")
     |> assign(:selected_test, test)
     |> load_tests()}
  end

  # A new test saved without closing: the editor opens again on the stored
  # test, at its edit route, with the same way back, in the test's own
  # editing session.
  def handle_info({:test_saved, {:created_open, test}}, socket) do
    query = if return_to = socket.assigns[:return_to], do: %{return_to: return_to}, else: %{}

    {:noreply,
     socket
     |> notify_test_saved("Test created successfully", test, get_return_path(socket))
     |> assign(:editor_dirty, false)
     |> assign(:editor_close_warning, false)
     |> load_tests()
     |> push_patch(to: ~p"/tests/#{test.id}/edit?#{query}")}
  end

  # The editing session the shown editor joined, left when the page moves
  # on to another editor or to the list (`ModalEditorNav`).
  def handle_info({:test_editor_session, editor_id, pid, client_id}, socket) do
    {:noreply,
     ModalEditorNav.track_session(
       socket,
       editor_id,
       pid,
       client_id,
       shown_editor_id(socket.assigns)
     )}
  end

  # The open editor only reads or watches: no Save.
  def handle_info({:test_editor_watching, watching?}, socket),
    do: {:noreply, assign(socket, :editor_watching, watching?)}

  # Whether the open editor's draft has unsaved changes, sent when it
  # changes: Close asks first while it has.
  def handle_info({:test_editor_dirty, dirty?}, socket) do
    {:noreply,
     socket
     |> assign(:editor_dirty, dirty?)
     |> assign(:editor_close_warning, dirty? and socket.assigns.editor_close_warning)}
  end

  # The editing session sends to this process; the open editor is the one
  # it is about.
  def handle_info({:editing, key, message}, socket) do
    if socket.assigns.show_editor and socket.assigns.selected_test do
      send_update(ReactiveProxyWeb.TestsLive.Editor,
        id: editor_id(socket.assigns.selected_test),
        editing_message: message,
        editing_key: key
      )
    end

    {:noreply, socket}
  end

  # The open editor discarded its draft and closes: a new test's (its
  # session is gone), or any, from the close warning's Discard and close.
  def handle_info({:test_draft_discarded, message}, socket) do
    {:noreply, socket |> notify_success(message) |> close_editor()}
  end

  def handle_info({:test_saved, action, saved_test}, socket) do
    message =
      case action do
        :created -> "Test created successfully"
        :updated -> "Test updated successfully"
        _ -> "Test saved successfully"
      end

    return_path = get_return_path(socket)

    socket =
      socket
      |> notify_test_saved(message, saved_test, return_path)
      |> assign(:show_editor, false)
      |> assign(:editor_dirty, false)
      |> assign(:editor_close_warning, false)
      |> assign(:selected_test, nil)
      |> load_tests()
      |> ModalEditorNav.push_return(return_path)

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

  # A test written anywhere, after the commit (`"tests:<tenant>"`, spec 061):
  # the list component gathers it (`ListChanges`). Its gathering and prune
  # timers fire here, in the LiveView's process, and are handed on the same way.
  # The tenant is compared because a tenant switch can leave the old tenant's
  # message in the mailbox.
  def handle_info({event, tenant_id, _id_or_ids, _meta} = message, socket)
      when event in [:test_changed, :tests_deleted] do
    if tenant_id == socket.assigns[:tenant_id],
      do: send_to_tests_list(socket, list_change: message)

    {:noreply, socket}
  end

  def handle_info(message, socket)
      when message in [:apply_list_changes, :prune_list_changes] do
    send_to_tests_list(socket, list_changes: message)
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

    if active_tab in @tests_list_tabs do
      component_id = "tests-list-tab-#{active_tab}"

      send_update(TestsListTab,
        id: component_id,
        staleness_check_complete: %{test_id: test_id, result: result}
      )
    end

    {:noreply, socket}
  end

  # A rule change (or a staleness run) retired candidates the ignore rules now
  # cover — refresh the row so the update badge and the review counts drop it.
  def handle_info({:candidates_swept, test_id, _count}, socket) do
    active_tab = socket.assigns.active_tab

    if active_tab in @tests_list_tabs do
      send_update(TestsListTab,
        id: "tests-list-tab-#{active_tab}",
        candidates_swept: %{test_id: test_id}
      )
    end

    {:noreply, socket}
  end

  def handle_info({:test_execution, test_id, _execution_result}, socket) do
    # The component manages the :tests stream, not the parent LiveView, so the
    # hit is queued here and handed over in a batch.
    {:noreply, queue_test_execution(socket, test_id)}
  end

  def handle_info(:flush_test_executions, socket) do
    # Each batch goes to the tab it was QUEUED for, never to whichever tab
    # happens to be active 400ms later — the component ids differ per tab, so
    # a tab switch inside the window would otherwise hand one list's ids to
    # the other list's component. Ids queued for a tab the user has since left
    # are dropped: that component is gone, and re-entering the tab reloads its
    # counts from the database anyway.
    active_tab = socket.assigns.active_tab

    case Map.get(socket.assigns.pending_execution_test_ids, active_tab) do
      nil ->
        :ok

      test_ids ->
        if MapSet.size(test_ids) > 0 do
          send_update(TestsListTab,
            id: "tests-list-tab-#{active_tab}",
            test_execution_batch: %{test_ids: MapSet.to_list(test_ids)}
          )
        end
    end

    {:noreply,
     socket
     |> assign(:pending_execution_test_ids, %{})
     |> assign(:test_execution_flush_scheduled, false)}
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
    {:noreply, push_patch(socket, to: scenarios_url(socket, %{}))}
  end

  def handle_info({:scenarios_tab_navigate, :new}, socket) do
    {:noreply, push_patch(socket, to: scenarios_url(socket, %{"action" => "new"}))}
  end

  def handle_info({:scenarios_tab_navigate, {:edit, scenario_id}}, socket) do
    {:noreply,
     push_patch(socket,
       to: scenarios_url(socket, %{"action" => "edit", "scenario_id" => scenario_id})
     )}
  end

  # ScenariosTab republishes its filters and page after every load, as a map
  # where nil means "back to the default, drop the param". Only a change
  # patches, and not while the editor is open over another route (the same
  # rule as `{:row_expansion_changed, _, _}`).
  def handle_info({:scenarios_tab_params_changed, changes}, socket) do
    url_params =
      Enum.reduce(changes, socket.assigns.url_params, fn
        {key, nil}, acc -> Map.delete(acc, key)
        {key, value}, acc -> Map.put(acc, key, value)
      end)

    current_uri = build_current_uri(url_params)
    uri_changed? = current_uri != socket.assigns.current_uri

    socket =
      socket
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)

    if uri_changed? and socket.assigns.live_action == :index do
      {:noreply, push_patch(socket, to: current_uri, replace: true)}
    else
      {:noreply, socket}
    end
  end

  # Handle ExecutionsTab URL param updates
  def handle_info({:executions_tab, {:update_url_params, exec_params}}, socket) do
    # Replace every param the tab owns with what it sent: a filter back at its
    # default, or page 1, is absent from the message and so leaves the URL.
    url_params =
      socket.assigns.url_params
      |> Map.drop(ExecutionsTab.url_param_keys())
      |> Map.merge(exec_params)

    path = "/tests?" <> SafeParams.encode_query(url_params)
    {:noreply, push_patch(socket, to: path, replace: true)}
  end

  # The item open in the list tab's test review, for the assistant's page
  # context; nil when no review is open.
  def handle_info({:assistant_review_item, item}, socket),
    do: {:noreply, assign(socket, :assistant_review_item, item)}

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

  def handle_info({:version_restore_failed, _resource_id}, socket) do
    {:noreply, notify_error(socket, "Failed to restore version")}
  end

  # Handle TestsListTab navigation
  def handle_info({:tests_list_tab_navigate, :new, test_type}, socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        url_params = socket.assigns.url_params || %{}
        # Include current params (tab, filters) so we can return to the same state
        params = Map.put(url_params, "type", to_string(test_type))
        {:noreply, push_navigate(socket, to: ~p"/tests/new?#{params}")}

      access ->
        {:noreply, refuse_test_create(socket, "new_test", access)}
    end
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
    # A filter change sends the list back to page 1, so the page goes too.
    url_params = Map.delete(socket.assigns.url_params, "tests_page")
    path = build_tests_url(url_params, socket.assigns.active_tab, filters)
    {:noreply, push_patch(socket, to: path, replace: true)}
  end

  # Handle TestsListTab URL params outside its filter form (sort, label
  # filters, page): a map of params, where nil means "back to the default,
  # drop the param". Only a change patches, and not while the editor is open
  # over another route, as for `{:scenarios_tab_params_changed, _}`.
  def handle_info({:tests_list_tab_params_changed, changes}, socket) do
    url_params =
      Enum.reduce(changes, socket.assigns.url_params, fn
        {key, nil}, acc -> Map.delete(acc, key)
        {key, value}, acc -> Map.put(acc, key, value)
      end)

    current_uri = build_current_uri(url_params)
    uri_changed? = current_uri != socket.assigns.current_uri

    socket =
      socket
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)

    if uri_changed? and socket.assigns.live_action == :index do
      {:noreply, push_patch(socket, to: current_uri, replace: true)}
    else
      {:noreply, socket}
    end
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

  # Handle expanded ROW changes from the tab components, so row expansion survives
  # modals, navigation away and back, and reloads. `key` is the URL param the tab
  # owns ("tests_row_expanded" for test rows, "scenarios_expanded" for scenario
  # rows); `expanded_set` is a MapSet of row ids.
  #
  # Components re-publish after every load, so only patch when the URI actually
  # changes — otherwise we'd spam the browser with identical patches. On the
  # :edit/:history/:new routes we keep the params but skip the patch: patching to
  # "/tests?..." there would run apply_action(:index) and close the open modal.
  def handle_info({:row_expansion_changed, key, expanded_set}, socket) do
    expanded_str = ExpansionIds.to_param(expanded_set)

    url_params =
      if expanded_str == "" do
        Map.delete(socket.assigns.url_params, key)
      else
        Map.put(socket.assigns.url_params, key, expanded_str)
      end

    current_uri = build_current_uri(url_params)
    uri_changed? = current_uri != socket.assigns.current_uri

    socket =
      socket
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)

    if uri_changed? and socket.assigns.live_action == :index do
      {:noreply, push_patch(socket, to: current_uri, replace: true)}
    else
      {:noreply, socket}
    end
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

    Logger.error("Probe failed for test #{test_id}: #{inspect(error)}")
    socket = notify_error(socket, "Probe failed")
    {:noreply, socket}
  end

  # Handle a manual scenario run started by ScenariosTab. The run's Task sends
  # these after `ScenarioExecutor.execute/3` returns, which yields one
  # execution per environment the scenario runs in.
  def handle_info({:scenario_complete, _scenario_id, executions}, socket)
      when is_list(executions) do
    results = executions |> Enum.map(& &1.execution_result) |> Enum.uniq() |> Enum.join(", ")
    {:noreply, notify_success(socket, "Scenario completed: #{results}")}
  end

  def handle_info({:scenario_error, scenario_id, :not_found}, socket) do
    Logger.error("Scenario #{scenario_id} could not be run: not found")
    {:noreply, notify_error(socket, "Scenario not found")}
  end

  def handle_info({:scenario_error, scenario_id, error}, socket) do
    Logger.error("Scenario #{scenario_id} failed: #{inspect(error)}")
    {:noreply, notify_error(socket, "Scenario failed")}
  end

  # ScenarioExecutor broadcasts every finished run (manual, scheduled, webhook)
  # on the topic ScenariosTab subscribes this process to. Refresh the tab's row
  # and executions. For a manual run the broadcast comes from the run's own
  # Task before its `{:scenario_complete, ...}`, so the row is current by the
  # time the notification shows.
  def handle_info({:scenario_execution, scenario_id, _execution_result}, socket) do
    if socket.assigns.active_tab == "scenarios" do
      send_update(ScenariosTab, id: "scenarios-tab", execution_finished: scenario_id)
    end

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
          notify_success(
            socket,
            "Found #{result.candidates_created} update(s) for this test" <> hidden_note(result)
          )

        true ->
          notify_info(socket, "No updates found" <> hidden_note(result))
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
         %{total: total, errors: errors} = outcome},
        socket
      ) do
    send_update(TestsListTab,
      id: component_id,
      node_bulk_complete: %{path: path, action: action, total: total, errors: errors}
    )

    # A static compiled version ignores the toggle the operator just made; the
    # single-row toggle warns about this and the bulk path must too.
    socket =
      outcome
      |> Map.get(:warnings, [])
      |> Enum.reduce(socket, &notify_warning(&2, &1))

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
          |> load_compilation_status(preserve_selections: true)
          |> notify_success(
            "#{type_label} compiled! Version #{compilation_result.metadata.version} " <>
              "(#{compilation_result.metadata.tests_count} tests)"
          )
          |> notify_compile_duplicate_warnings(compilation_result.metadata)

        {:error, :no_tests} ->
          notify_warning(socket, "No tests to compile")

        {:error, {:no_tests, type_label}} ->
          notify_warning(socket, "No #{type_label} to compile")

        {:error, error} ->
          Logger.error("Compilation failed: #{inspect(error)}")
          notify_error(socket, "Compilation failed")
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
    url_params =
      FrozenWindow.put_param(socket.assigns.url_params, if(paused, do: FrozenWindow.anchor_now()))

    {:noreply, push_patch(socket, to: build_current_uri(url_params), replace: true)}
  end

  # A review verdict somebody made (`Testing.Review.notify/2`), this page's
  # own included: the list tab restreams the row and, when the verdict is on
  # its open review, updates the queue and the modal.
  def handle_info({:review_decided, event}, socket) do
    forward_to_list_tab(socket, review_decided: event)
    {:noreply, socket}
  end

  # The tenant's shared review session (`Review.Session`) — who is in it,
  # on which item, and the agents' proposals — for the list tab whose review
  # joined it. The LiveView pid is the session's client, so it lands here.
  def handle_info({:review, tenant_id, message}, socket) when is_binary(tenant_id) do
    forward_to_list_tab(socket, review_message: message)
    {:noreply, socket}
  end

  # Catch-all for unexpected messages - helps diagnose wake-up issues
  def handle_info(unexpected_msg, socket) do
    Logger.error(
      "[TestsLive] Received unexpected message: #{inspect(unexpected_msg, limit: 200)}"
    )

    {:noreply, socket}
  end

  # The list tab on screen, if one is (the component's id names its tab).
  defp send_to_tests_list(socket, assigns) do
    active_tab = socket.assigns.active_tab

    if active_tab in @tests_list_tabs,
      do: send_update(TestsListTab, [id: "tests-list-tab-#{active_tab}"] ++ assigns)
  end

  # Private functions

  # Collects executed test ids under the tab that will render them and
  # schedules a single flush. Work is skipped entirely off the list tabs —
  # nothing there renders a match count.
  defp queue_test_execution(socket, test_id) do
    active_tab = socket.assigns.active_tab

    if active_tab in @tests_list_tabs do
      pending = socket.assigns.pending_execution_test_ids

      queued =
        pending
        |> Map.get(active_tab, MapSet.new())
        |> MapSet.put(to_string(test_id))

      socket =
        assign(socket, :pending_execution_test_ids, Map.put(pending, active_tab, queued))

      if socket.assigns.test_execution_flush_scheduled do
        socket
      else
        Process.send_after(self(), :flush_test_executions, @test_execution_flush_ms)
        assign(socket, :test_execution_flush_scheduled, true)
      end
    else
      socket
    end
  end

  # Opens the compile-options modal for the given test type (licensing gated,
  # same gate the direct compile used to enforce).
  defp open_compile_modal(socket, test_type) do
    if compiled_tests_licensed?() do
      {tests, duplicate_groups} =
        load_tests_for_compile_modal(
          socket.assigns.tenant_id,
          socket.assigns.current_user,
          test_type
        )

      {:noreply,
       socket
       |> assign(:show_compile_modal, true)
       |> assign(:compile_modal_type, test_type)
       |> assign(:compile_modal_tests, tests)
       |> assign(:compile_duplicate_groups, duplicate_groups)
       # Nothing preselected — the user picks tests (directly or via
       # filter + "Select filtered") when using the selected scope.
       |> assign(:compile_selected_ids, MapSet.new())
       |> assign(:compile_test_filter, "")
       |> assign(:compile_form, new_compile_form())}
    else
      {:noreply, refuse_unlicensed(socket, "open_compile_modal (#{test_type})")}
    end
  end

  defp compiled_tests_licensed?, do: ReactiveProxy.Licensing.feature_enabled?(:compiled_tests)

  defp delete_version(socket, test_type, version) do
    tenant_id = socket.assigns.tenant_id

    # If deleting the active version, switch to interpreted mode first
    if Map.get(socket.assigns.active_versions, test_type) == version do
      TestsStorage.set_active_version_by_type(tenant_id, test_type, nil)
    end

    case TestsStorage.delete_version_by_type(tenant_id, version, test_type) do
      :ok ->
        socket =
          socket
          |> load_compilation_status(preserve_selections: true)
          |> notify_success("#{test_type} version #{version} deleted successfully")

        {:noreply, socket}

      {:error, reason} ->
        Logger.error("Failed to delete #{test_type} version #{version}: #{inspect(reason)}")
        {:noreply, notify_error(socket, "Failed to delete version #{version}")}
    end
  end

  defp refuse_unlicensed(socket, event) do
    Logger.warning(
      "#{event} refused for tenant #{socket.assigns.tenant_id}: compiled mocks and spies " <>
        "are not covered by the current licence"
    )

    notify_error(socket, @unlicensed_compile_message)
  end

  # The panel stays visible without the licence only while a version is
  # active. Nothing on the data plane checks the licence, so an active version
  # keeps serving after a lapse and the tenant must still be able to switch
  # back to interpreted mode. Versions that are merely stored are left alone.
  # `compiled_enabled` is left out on purpose: it defaults to true and does
  # nothing without an active version.
  defp show_compile_panel?(licensed, active_versions) do
    licensed or Enum.any?(Map.values(active_versions), &(not is_nil(&1)))
  end

  defp reset_compile_modal(socket) do
    socket
    |> assign(:show_compile_modal, false)
    |> assign(:compile_modal_type, nil)
    |> assign(:compile_modal_tests, [])
    |> assign(:compile_duplicate_groups, [])
    |> assign(:compile_selected_ids, MapSet.new())
    |> assign(:compile_test_filter, "")
    |> assign(:compile_form, new_compile_form())
  end

  # Case-insensitive substring filter on the test name or its labels. Only
  # affects which tests are VISIBLE in the modal list — selection state is
  # kept for hidden tests.
  defp filter_compile_tests(tests, filter) do
    needle = filter |> to_string() |> String.trim() |> String.downcase()

    if needle == "" do
      tests
    else
      Enum.filter(tests, &compile_test_matches?(&1, needle))
    end
  end

  # Matches the test name or any label. Labels are matched against their
  # combined "key: value" rendering (the same string shown on the row), which
  # also covers key-only and value-only queries. Values are stringified
  # defensively — label values should be strings but are stored in a plain map.
  defp compile_test_matches?(test, needle) do
    String.contains?(String.downcase(test.name || ""), needle) or
      Enum.any?(test.labels, fn {key, value} ->
        String.contains?(String.downcase("#{key}: #{value}"), needle)
      end)
  end

  defp visible_compile_test_ids(socket) do
    socket.assigns.compile_modal_tests
    |> filter_compile_tests(socket.assigns.compile_test_filter)
    |> MapSet.new(& &1.id)
  end

  # Hover tooltip for a modal test row listing ALL its labels ("key: value,
  # ..."); nil when the test has no labels so no empty title is rendered.
  defp compile_test_labels_title(test) do
    if map_size(test.labels) == 0 do
      nil
    else
      test.labels
      |> Enum.sort()
      |> Enum.map_join(", ", fn {key, value} -> "#{key}: #{value}" end)
    end
  end

  # After an enable/disable toggle: if compiled matching is on and the active
  # compiled version for this test's type was built with runtime_toggling:
  # false (a "static" version), the toggle has no effect on compiled matching
  # until a recompile — warn so the user isn't surprised by a mock that keeps
  # (or stops) serving. Warning only by design; we never auto-recompile.
  defp maybe_warn_static_compiled_version(socket, tenant_id, test_type)
       when test_type in [:mock, :spy] do
    case TestsStorage.active_version_static(tenant_id, test_type) do
      {:static, version} ->
        notify_warning(socket, static_version_toggle_warning(test_type, version))

      :runtime_toggled ->
        socket
    end
  end

  defp maybe_warn_static_compiled_version(socket, _tenant_id, _test_type), do: socket

  @doc false
  # Shared with TestsListTab so both toggle surfaces warn identically.
  def static_version_toggle_warning(test_type, version) do
    "The active compiled #{test_type} version (v#{version}) is static — " <>
      "this toggle does not affect compiled matching until you recompile"
  end

  defp new_compile_form do
    to_form(
      %{"name" => "", "include_disabled" => "true", "static" => "false", "scope" => "all"},
      as: :compile
    )
  end

  # Surfaces the compiler's duplicate-condition findings after a compile: the
  # shadowed tests are in the module but can never match while the test that
  # shadows them stays enabled.
  defp notify_compile_duplicate_warnings(socket, %{duplicate_warnings: [_ | _] = warnings}) do
    count = length(warnings)
    plural = if count == 1, do: "test is", else: "tests are"

    notify_warning(
      socket,
      "#{count} compiled #{plural} unreachable: identical match conditions as an earlier test " <>
        "(see the compile dialog or logs for details)"
    )
  end

  defp notify_compile_duplicate_warnings(socket, _metadata), do: socket

  # Full per-type test list for the compile-options modal (name + enabled flag
  # only) plus the duplicate-condition groups for the info banner. The visible
  # table may be filtered/paginated, so we fetch the same way do_compile_tests
  # reads tests.
  defp load_tests_for_compile_modal(tenant_id, current_user, test_type) do
    Test
    |> Ash.Query.for_read(:list_by_priority, %{}, actor: current_user)
    |> Ash.read(tenant: tenant_id)
    |> case do
      {:ok, tests} ->
        typed_tests = Enum.filter(tests, &(&1.type == test_type))

        slim =
          Enum.map(
            typed_tests,
            &%{id: &1.id, name: &1.name, enabled: &1.enabled, labels: &1.labels || %{}}
          )

        {slim, TestsCompiler.duplicate_condition_groups(typed_tests)}

      {:error, error} ->
        Logger.error(
          "Failed to load #{test_type} tests for compile modal (tenant #{tenant_id}): #{inspect(error)}"
        )

        {[], []}
    end
  end

  # Parses the modal form params and kicks off the async compile.
  defp start_compile_from_modal(socket, params) do
    test_type = socket.assigns.compile_modal_type
    scope = Map.get(params, "scope", "all")

    test_ids =
      if scope == "selected" do
        MapSet.to_list(socket.assigns.compile_selected_ids)
      else
        nil
      end

    if test_ids == [] do
      {:noreply, notify_error(socket, "Select at least one test to compile")}
    else
      tenant_id = socket.assigns.tenant_id
      current_user = socket.assigns.current_user

      compile_opts = [
        name: Map.get(params, "name"),
        include_disabled: Map.get(params, "include_disabled", "true") == "true",
        # "Static version" checkbox — compiles the runtime enabled-check out
        runtime_toggling: Map.get(params, "static", "false") != "true",
        test_ids: test_ids
      ]

      socket =
        socket
        |> reset_compile_modal()
        |> assign(:compiling, true)

      liveview_pid = self()

      Task.start(fn ->
        result = do_compile_tests(tenant_id, test_type, current_user, compile_opts)
        send(liveview_pid, {:compilation_complete, result})
      end)

      {:noreply, socket}
    end
  end

  # Compile tests for a tenant (runs in Task)
  # test_type must be :mock or :spy
  # compile_opts: :name, :include_disabled, :runtime_toggling, :test_ids
  # (see TestsCompiler.compile_tests/3)
  defp do_compile_tests(tenant_id, test_type, current_user, compile_opts)
       when test_type in [:mock, :spy] do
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
          "host_pattern" => test.host_pattern,
          "conditions" => test.conditions || %{},
          "assertions" => test.assertions || %{},
          "status_code" => test.status_code,
          "response_headers" => test.response_headers || %{},
          "response_text_body" => test.response_text_body,
          "response_binary_body" => test.response_binary_body,
          "response_delay_ms" => test.response_delay_ms || 0,
          "response_content_type" => test.response_content_type,
          "response_content_encoding" => test.response_content_encoding,
          "response_script" => test.response_script,
          # environment_id drives runtime {{VARIABLE}} loading; inserted_at
          # drives interpreted-order tie-breaking (see TestsCompiler).
          "environment_id" => test.environment_id,
          "inserted_at" => test.inserted_at,
          "updated_at" => test.updated_at
        }
      end)

    type_label = "#{test_type}s"

    opts =
      [test_type: test_type] ++
        Keyword.take(compile_opts, [:name, :include_disabled, :runtime_toggling, :test_ids])

    if tests == [] do
      {:error, {:no_tests, type_label}}
    else
      case TestsCompiler.compile_and_store(tenant_id, tests, opts) do
        {:ok, result} ->
          # Don't auto-activate - user must explicitly click "Activate"
          {:ok, result}

        {:error, error} ->
          {:error, error}
      end
    end
  end

  # Load compilation status for the tenant. Version state (available, active,
  # selected, names) is held per test type — the panel shows a mock and a spy
  # selector side by side.
  # With preserve_selections: true (activate/delete/compile reloads), a pending
  # dropdown choice for the *other* test type survives the reload instead of
  # snapping back to that type's active version. Mount and tenant switch use
  # the default reset-to-active.
  # The status line's "Recompile needed": an active mock or spy version was
  # compiled under other matching semantics (see NeedsRecompile).
  defp tests_need_recompile?(nil), do: false

  defp tests_need_recompile?(status),
    do: NeedsRecompile.needs_recompile?(status.active_versions, status.semantics_version)

  defp load_compilation_status(socket, opts \\ []) do
    tenant_id = socket.assigns.tenant_id

    # Re-read with every status load (mount and after each compile, activate
    # or delete) so the panel follows a licence that lapses while the page is
    # open. The handlers never trust this assign; they ask Licensing again.
    socket = assign(socket, :compiled_tests_licensed, compiled_tests_licensed?())

    case TestsStorage.get_compilation_status(tenant_id) do
      {:ok, status} ->
        available_by_type = status.available_versions_by_type || %{}
        active_by_type = status.active_versions || %{}

        active = %{
          mock: Map.get(active_by_type, "mock"),
          spy: Map.get(active_by_type, "spy")
        }

        # Bounded by the tenant's compiled-version retention, so the dropdown
        # offers exactly what is kept — see `CompiledVersions`.
        limit = CompiledVersions.limit(tenant_id)

        preserve? = Keyword.get(opts, :preserve_selections, false)
        current = if preserve?, do: socket.assigns.selected_versions, else: active

        # The window adds the active version back when it is older than the
        # window; a pending selection the user is preserving gets the same
        # treatment, or the <select> would silently snap to its first option.
        available = %{
          mock:
            windowed(Map.get(available_by_type, "mock", []), [active.mock, current.mock], limit),
          spy: windowed(Map.get(available_by_type, "spy", []), [active.spy, current.spy], limit)
        }

        selected =
          if preserve? do
            %{
              mock: reconcile_selection(current.mock, active.mock, available.mock),
              spy: reconcile_selection(current.spy, active.spy, available.spy)
            }
          else
            active
          end

        socket
        |> assign(:compilation_status, status)
        |> assign(:available_versions_by_type, available)
        |> assign(:active_versions, active)
        |> assign(:selected_versions, selected)
        |> assign(:version_names_by_type, %{
          mock: load_version_names(tenant_id, :mock),
          spy: load_version_names(tenant_id, :spy)
        })

      {:error, :not_found} ->
        assign_empty_version_state(socket)

      {:error, error} ->
        Logger.error("Failed to load compilation status: #{inspect(error)}")
        assign_empty_version_state(socket)
    end
  end

  # nil (None/Interpreted) is always a valid pending choice; a pending version
  # survives only while it still exists, so a selection pointing at a
  # just-deleted version falls back to the active one.
  defp windowed(versions, pinned, limit) do
    Enum.reduce(pinned, CompiledVersions.recent(versions, nil, limit), fn pin, acc ->
      if is_integer(pin) and pin in versions and pin not in acc,
        do: Enum.sort([pin | acc], :desc),
        else: acc
    end)
  end

  defp reconcile_selection(nil, _active, _available), do: nil

  defp reconcile_selection(selected, active, available) do
    if selected in available, do: selected, else: active
  end

  defp assign_empty_version_state(socket) do
    socket
    |> assign(:compilation_status, nil)
    |> assign(:available_versions_by_type, %{mock: [], spy: []})
    |> assign(:active_versions, %{mock: nil, spy: nil})
    |> assign(:selected_versions, %{mock: nil, spy: nil})
    |> assign(:version_names_by_type, %{mock: %{}, spy: %{}})
  end

  # %{version => %{name: name-or-nil, static?: bool}} lookup for the version
  # dropdown labels. Falls back to an empty map (plain "Version N" labels) if
  # the details read fails.
  defp load_version_names(tenant_id, test_type) do
    case TestsStorage.list_version_details_by_type(tenant_id, test_type) do
      {:ok, details} ->
        Map.new(details, fn detail ->
          {detail.version, %{name: detail.name, static?: detail.runtime_toggling == false}}
        end)

      {:error, error} ->
        Logger.error(
          "Failed to load #{test_type} version details for tenant #{tenant_id}: #{inspect(error)}"
        )

        %{}
    end
  end

  # Label for a version <option>: "Version N", plus the optional compile-time
  # name, a "static" marker for versions compiled without runtime toggling,
  # and an active-version checkmark.
  defp version_option_label(version, version_names, active_version) do
    info = Map.get(version_names, version) || %{}

    label =
      case Map.get(info, :name) do
        nil -> "Version #{version}"
        name -> "Version #{version} — #{name}"
      end

    label = if Map.get(info, :static?), do: label <> " (static)", else: label

    if active_version == version, do: label <> " ✓", else: label
  end

  # One compile-panel row: Compile button + version selector + per-version
  # controls for a single test type. The panel renders one row for :mock and
  # one for :spy; fixed widths on the button and label keep the two rows'
  # dropdowns vertically aligned.
  attr :type, :atom, required: true, values: [:mock, :spy]
  attr :compiling, :boolean, required: true
  attr :available_versions, :list, required: true
  attr :active_version, :any, required: true
  attr :selected_version, :any, required: true
  attr :version_names, :map, required: true

  attr :licensed, :boolean,
    default: true,
    doc: """
    false renders the lapsed mode: no Compile, Source or Delete button, and
    only None (Interpreted) can be applied.
    """

  attr :writable, :boolean,
    default: false,
    doc: """
    whether the viewer holds a test-writing role; without it the row shows
    the versions and nothing that changes them
    """

  attr :source_download, :boolean,
    default: false,
    doc: """
    whether the viewer may download a version's source, which holds the
    stored values of the tests compiled into it
    """

  defp compile_type_row(assigns) do
    {label, compile_event, button_id} =
      case assigns.type do
        :mock -> {"Mocks", "compile_mocks", "compile-mocks-button"}
        :spy -> {"Spies", "compile_spies", "compile-spies-button"}
      end

    assigns =
      assigns
      |> assign(:type_str, to_string(assigns.type))
      |> assign(:label, label)
      |> assign(:compile_event, compile_event)
      |> assign(:button_id, button_id)

    ~H"""
    <div id={"compile-row-#{@type_str}"} class="flex flex-wrap items-center gap-3">
      <button
        :if={@licensed and @writable}
        id={@button_id}
        phx-click={@compile_event}
        disabled={@compiling}
        class={[
          "inline-flex items-center justify-center gap-2 w-40 px-3 py-2 text-sm font-medium rounded-md shadow-sm transition-colors shrink-0",
          if(@compiling,
            do: "bg-gray-300 dark:bg-gray-600 text-gray-500 dark:text-gray-300 cursor-wait",
            else: "bg-green-700 hover:bg-green-800 text-white"
          )
        ]}
      >
        <%= if @compiling do %>
          <.icon name="hero-arrow-path" class="w-4 h-4 animate-spin" /> Compiling...
        <% else %>
          <.icon name="hero-cpu-chip" class="w-4 h-4" /> Compile {@label}
        <% end %>
      </button>

      <form
        phx-change="select_version"
        id={"version-selector-form-#{@type_str}"}
        class="flex flex-wrap items-center gap-2"
      >
        <input type="hidden" name="type" value={@type_str} />
        <label
          for={"version-select-#{@type_str}"}
          class="w-24 text-sm text-gray-600 dark:text-gray-300"
        >
          {if @type == :spy, do: "Spy version", else: "Mock version"}
        </label>
        <select
          name="version"
          id={"version-select-#{@type_str}"}
          aria-label={"Select #{@type_str} version"}
          disabled={@compiling}
          class="rp-input block w-48 text-sm"
        >
          <option value="" selected={@selected_version == nil}>None (Interpreted)</option>
          <%= for version <- @available_versions do %>
            <option value={to_string(version)} selected={@selected_version == version}>
              {version_option_label(version, @version_names, @active_version)}
            </option>
          <% end %>
        </select>

        <%!-- Activate Button (when selected differs from active). Without the
              licence only None can be applied. --%>
        <%= if @writable and @selected_version != @active_version and
              (@licensed or is_nil(@selected_version)) do %>
          <button
            type="button"
            id={"activate-version-#{@type_str}"}
            phx-click="set_active_version"
            phx-value-version={if @selected_version, do: to_string(@selected_version), else: ""}
            phx-value-type={@type_str}
            class="inline-flex items-center px-3 py-2 border border-green-300 dark:border-green-600 text-sm leading-4 font-medium rounded-md text-green-700 dark:text-green-300 bg-white dark:bg-gray-700 hover:bg-green-50 dark:hover:bg-green-900/20 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-green-500"
            title={
              if @selected_version,
                do: "Activate #{@type_str} Version #{@selected_version}",
                else: "Switch #{@type_str}s to Interpreted Mode"
            }
          >
            <.icon name="hero-check" class="h-4 w-4 mr-1" /> Activate
          </button>
        <% end %>

        <%!-- Download Source Button --%>
        <%= if @licensed && @selected_version && @source_download do %>
          <button
            type="button"
            id={"download-source-#{@type_str}"}
            phx-click="download_source"
            phx-value-version={@selected_version}
            phx-value-type={@type_str}
            class="rp-btn rp-btn-secondary"
            title={"Download source code for #{@type_str} Version #{@selected_version}"}
          >
            <.icon name="hero-arrow-down-tray" class="h-4 w-4 mr-1" /> Source
          </button>
        <% end %>

        <%!-- Delete Version Button --%>
        <%= if @writable && @licensed && @selected_version do %>
          <button
            type="button"
            id={"delete-version-#{@type_str}"}
            phx-click="delete_version"
            phx-value-version={@selected_version}
            phx-value-type={@type_str}
            data-confirm={"Are you sure you want to delete #{@type_str} Version #{@selected_version}? This cannot be undone."}
            class="rp-btn rp-btn-danger-outline px-2"
            title={"Delete #{@type_str} Version #{@selected_version}"}
          >
            <.icon name="hero-trash" class="h-4 w-4" />
          </button>
        <% end %>
      </form>

      <%!-- Per-type status --%>
      <%= cond do %>
        <% @selected_version && @selected_version == @active_version -> %>
          <span
            class="rp-pill rp-pill-round rp-pill-green"
            title={"This #{@type_str} version is currently active"}
          >
            <.icon name="hero-check-circle" class="h-3 w-3 mr-1" /> Active
          </span>
        <% @active_version -> %>
          <span class="text-xs text-gray-600 dark:text-gray-400">v{@active_version} active</span>
        <% true -> %>
          <span class="text-xs text-gray-600 dark:text-gray-400">Not compiled</span>
      <% end %>
    </div>
    """
  end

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
        Test.record_staleness_state(test, %{update_available: has_pending},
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

              Phoenix.PubSub.unsubscribe(ReactiveProxy.PubSub, "tests:#{current_tenant_id}")
              Phoenix.PubSub.subscribe(ReactiveProxy.PubSub, "tests:#{tenant.id}")
            end

            socket
            |> assign(:tenant_id, tenant.id)
            |> assign(:current_tenant, tenant)
            |> assign(
              :current_user,
              %{user | current_tenant: tenant, current_tenant_id: tenant.id}
            )
            |> assign(:masking_permitted, MaskingAccess.unmasked?(user, tenant.id))
            |> assign_test_write_access()
            |> assign_tenant_admin()
            |> load_compilation_status()

          {:error, _reason} ->
            socket
        end
    end
  end

  defp submit_compile(socket, params) do
    cond do
      not compiled_tests_licensed?() ->
        {:noreply, refuse_unlicensed(socket, "submit_compile")}

      socket.assigns.compiling ->
        {:noreply, socket}

      true ->
        start_compile_from_modal(socket, params)
    end
  end

  defp toggle_compiled_enabled(socket) do
    tenant_id = socket.assigns.tenant_id
    current_status = socket.assigns.compilation_status
    current_enabled = (current_status && current_status.compiled_enabled) || false
    new_enabled = !current_enabled

    # Only ENABLING compiled tests is licensed — disabling reverts to the free
    # interpreted mode and must stay possible after a license lapse.
    if not new_enabled or compiled_tests_licensed?() do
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
      {:noreply, refuse_unlicensed(socket, "toggle_compiled_enabled")}
    end
  end

  defp set_active_version(socket, test_type, version) do
    tenant_id = socket.assigns.tenant_id

    # Mirrors the MCP tool: only a non-nil version is licensed. Reverting to
    # interpreted mode (nil) is the free-tier default and must stay open
    # after the compiled_tests licence lapses.
    if is_nil(version) or compiled_tests_licensed?() do
      maybe_load_module(tenant_id, test_type, version)
      handle_set_active_version_result(socket, tenant_id, test_type, version)
    else
      {:noreply,
       socket
       |> refuse_unlicensed("set_active_version (#{test_type} v#{version})")
       |> load_compilation_status(preserve_selections: true)}
    end
  end

  # Which compiled version answers live traffic is a test write, and
  # `TestsStorage` writes as the system actor, so no resource policy stands
  # behind these events: the role is read here, fresh, for each one.
  defp with_compiled_write(socket, event, fun) do
    case TestWriteAccess.check(socket.assigns.current_user, socket.assigns.tenant_id) do
      :granted -> fun.()
      access -> {:noreply, refuse_test_write(socket, event, access, "change compiled tests")}
    end
  end

  # Computed at mount and on a tenant change, never per render. `:unknown`
  # (the membership read failed) renders like `:denied`; the two differ only
  # in what a refused event tells the user. Only the mount passes
  # `memberships` (its `:mount_memberships`); a tenant change reads again.
  defp assign_test_write_access(socket, memberships \\ nil) do
    access =
      TestWriteAccess.check(
        socket.assigns[:current_user],
        socket.assigns[:tenant_id],
        memberships
      )

    socket
    |> assign(:test_write_access, access)
    |> assign(:can_create_test, TestWriteAccess.granted?(access))
  end

  # For TestsListTab, which shows tenant-admin-only controls: the licensed
  # super admin or an enabled tenant admin. Read here, at mount and on a
  # tenant change, so the tab does not read the membership itself.
  defp assign_tenant_admin(socket, memberships \\ nil) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    assign(
      socket,
      :tenant_admin,
      not is_nil(user) and not is_nil(tenant_id) and
        (SuperAdminCheck.match?(user, %{}, []) or
           TenantRole.tenant_admin?(user, tenant_id, memberships))
    )
  end

  defp refuse_test_create(socket, event, access),
    do: refuse_test_write(socket, event, access, "create tests")

  # `action` completes "You don't have permission to …": creating a test and
  # running a probe by hand need the same role.
  defp refuse_test_write(socket, event, access, action) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    TestWriteAccess.log_refusal("TestsLive #{event}", user, tenant_id, access)

    socket
    |> assign(:test_write_access, access)
    |> assign(:can_create_test, false)
    |> notify_error(TestWriteAccess.refusal_message(access, action))
  end

  defp save_test(socket, selected_test, updating?, test_params) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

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
          |> ModalEditorNav.push_return(return_path)

        {:noreply, socket}

      {:error, %Ash.Error.Forbidden{} = error} ->
        Logger.warning(
          "[TestsLive] save_test refused by policy for user #{current_user.id} in tenant " <>
            "#{inspect(tenant_id)}: #{inspect(error)}"
        )

        action = if updating?, do: "change this test", else: "create tests"
        {:noreply, notify_error(socket, TestWriteAccess.refusal_message(:denied, action))}

      {:error, error} ->
        Logger.error("Failed to save test: #{inspect(error)}")
        socket = notify_error(socket, "Failed to save test: #{format_ash_error(error)}")
        {:noreply, socket}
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

  # format_ash_error/1 comes from the imported NotificationHelpers.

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
  # The save navigates away, often back to the monitor when the operator got
  # here from a recorded exchange, so the toast carries a link to the test it
  # just wrote. Without one the message names a test the operator then has to go
  # and find in the list.
  #
  # The link carries `return_to` as well, so following it and then cancelling
  # lands back where they started rather than on the tests page. The toast
  # region is appended to `<body>`, outside the LiveView container, so it
  # survives the navigation that follows this.
  defp notify_test_saved(socket, message, saved_test, return_path) do
    edit_url = ~p"/tests/#{saved_test.id}/edit?return_to=#{return_path}"

    socket
    |> put_flash(:info, message)
    |> push_event("notification", %{
      type: "success",
      message: message,
      link: edit_url,
      link_text: "Edit #{String.downcase(type_label(saved_test.type))}",
      duration: 10_000
    })
  end

  # Closing the editor, by any of its ways out: back to where it opened
  # from.
  defp close_editor(socket) do
    socket
    |> assign(:show_editor, false)
    |> assign(:editor_dirty, false)
    |> assign(:editor_close_warning, false)
    |> assign(:selected_test, nil)
    |> ModalEditorNav.push_return(get_return_path(socket))
  end

  # The editor component's id: the test's, or `:new` for one not saved.
  defp editor_id(test), do: Map.get(test, :id) || :new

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
        |> TrafficQuery.all_history("last 10 executions of one test, however old")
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

  # The scenario editor opens as a `patch` on this LiveView, so its URL has to
  # carry the rest of the query string: `handle_params` re-reads the tab,
  # filters and row expansion from params on every pass, and a bare
  # "/tests?tests_tab=scenarios&action=new" drops all of them.
  #
  # `action`/`scenario_id` are stripped first and re-added only for the editor
  # routes. `url_params` keeps whatever came in, so without the strip, closing
  # (which passes an empty map) would patch straight back to `action=new` and
  # re-open the editor it just closed.
  defp scenarios_url(socket, editor_params) do
    socket.assigns.url_params
    |> Map.drop(["action", "scenario_id"])
    |> Map.merge(editor_params)
    |> build_tests_url("scenarios", socket.assigns.filters)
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

  # Hands a PubSub or session message to the list tab on screen, when one is.
  defp forward_to_list_tab(socket, update) do
    active_tab = socket.assigns.active_tab

    if active_tab in @tests_list_tabs do
      send_update(TestsListTab, [id: "tests-list-tab-#{active_tab}"] ++ update)
    end

    :ok
  end

  defp get_memory do
    {:memory, memory} = Process.info(self(), :memory)
    memory
  end

  defp format_memory(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_memory(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_memory(bytes), do: "#{Float.round(bytes / 1_048_576, 2)} MB"

  # Changes the check found but did not offer, because they were dismissed
  # before. Said out loud so a quiet check is not mistaken for a clean one.
  defp hidden_note(%{hidden_by_dismissal: n}) when n > 0,
    do: " (#{n} already dismissed, not shown again)"

  defp hidden_note(_result), do: ""
end
