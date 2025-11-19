defmodule ReactiveProxyWeb.TestsLive do
  @moduledoc """
  LiveView for managing tests (mocks and assertions).
  """

  use ReactiveProxyWeb, :live_view
  require Logger
  require Ash.Query
  import ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    Logger.info("[Tests] Mounting TestsLive")

    # Get tenant from current user
    current_user = socket.assigns[:current_user]
    tenant_id = current_user.current_tenant_id

    # Initialize filters
    initial_filters = %{
      "all" => "",
      "type" => "all",
      "enabled" => "all",
      "name" => "",
      "row_limit" => "100"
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
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:test_executions, %{})
      |> assign(:current_page, 1)
      |> assign(:per_page, get_row_limit(initial_filters))
      |> assign(:total_pages, 0)
      |> assign(:show_editor, false)
      |> assign(:selected_test, nil)
      |> assign(:timezone, "UTC")
      |> stream(:tests, [], reset: true)
      |> load_tests()

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :edit, %{"id" => id} = params) do
    case Ash.get(Test, id, actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id) do
      {:ok, test} ->
        socket
        |> assign(:page_title, "Edit Test")
        |> assign(:selected_test, test)
        |> assign(:show_editor, true)
        |> assign(:return_to, Map.get(params, "return_to"))

      {:error, _} ->
        socket
        |> put_flash(:error, "Test not found")
        |> push_navigate(to: ~p"/tests")
    end
  end

  defp apply_action(socket, :new, _params) do
    socket
    |> assign(:page_title, "New Test")
    |> assign(:selected_test, %{
      type: :mock,
      enabled: true,
      priority: 100,
      conditions: %{},
      assertions: %{},
      response_headers: %{},
      response_text_body: "",
      status_code: 200,
      response_delay_ms: 0
    })
    |> assign(:show_editor, true)
    |> assign(:return_to, nil)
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
    Logger.info("[Tests] Updating filters")

    # Update filter count
    active_count = count_active_filters(filters)

    # Check if page size changed
    old_page_size = get_row_limit(socket.assigns.filters)
    new_page_size = get_row_limit(filters)

    socket =
      socket
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:active_filter_count, active_count)
      |> then(fn s ->
        if old_page_size != new_page_size do
          s |> assign(:per_page, new_page_size)
        else
          s
        end
      end)

    {:noreply, socket}
  end

  def handle_event("clear_filters", _params, socket) do
    initial_filters = %{
      "all" => "",
      "type" => "all",
      "enabled" => "all",
      "name" => "",
      "row_limit" => "100"
    }

    socket =
      socket
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:active_filter_count, 0)

    {:noreply, socket}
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

  def handle_event("check_for_updates", %{"test-id" => _test_id}, socket) do
    tenant_id = socket.assigns.tenant_id

    # Queue an Oban job to check this specific test for staleness
    %{tenant_id: tenant_id}
    |> ReactiveProxy.Workers.MockStalenessChecker.new()
    |> Oban.insert()

    socket = notify_success(socket, "Staleness check queued - results will appear shortly")
    {:noreply, socket}
  end

  def handle_event("view_diff", %{"candidate-id" => _candidate_id, "test-id" => _test_id}, socket) do
    # For now, just show a notification that the diff viewer is coming soon
    # In a future iteration, this would open a modal with side-by-side diff
    socket = notify_info(socket, "Diff viewer coming soon - use apply/dismiss for now")
    {:noreply, socket}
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
        last_updated_from_exchange_id: exchange.id,
        update_available: false
      }

      case Test.update(test, update_params, actor: current_user, tenant: tenant_id) do
        {:ok, _updated_test} ->
          # Mark candidate as applied
          TestUpdateCandidate.apply_update(candidate, actor: current_user, tenant: tenant_id)

          socket =
            socket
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
        %{"candidate-id" => candidate_id, "test-id" => _test_id},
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
          socket =
            socket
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
    {:noreply, socket}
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
      if not Map.has_key?(test_executions, test_id) do
        Logger.debug("[Tests] Loading executions for test_id: #{test_id}")
        socket = load_test_executions(socket, test_id)

        # Force re-render of the stream item by getting fresh test data and streaming it
        tenant_id = socket.assigns.tenant_id
        current_user = socket.assigns.current_user

        case Test
             |> Ash.Query.for_read(:read, %{}, tenant: tenant_id)
             |> Ash.Query.filter(id == ^test_id)
             |> Ash.Query.load([:match_count, :update_candidates])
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
            stream_insert(socket, :tests, test)

          _ ->
            socket
        end
      else
        Logger.debug("[Tests] Executions already loaded for test_id: #{test_id}")
        socket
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
           |> Ash.Query.load([:match_count, :update_candidates])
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

  # Private functions

  defp load_tests(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    filters = socket.assigns.filters
    page = socket.assigns.current_page
    per_page = socket.assigns.per_page

    # Apply filters
    _query = build_query(filters, tenant_id, current_user)

    # Get paginated results
    offset = (page - 1) * per_page

    # Use Ash.read directly to avoid caching issues
    tests =
      try do
        Test
        |> Ash.Query.sort([:priority, :inserted_at])
        |> Ash.Query.load([:match_count, :update_candidates])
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
        |> Ash.read!(actor: current_user, tenant: tenant_id)
        |> apply_filters(filters)
        |> Enum.slice(offset, per_page)
      rescue
        error ->
          require Logger
          Logger.error("Failed to load tests: #{inspect(error)}")
          []
      end

    # Get total count
    total_count =
      try do
        Test
        |> Ash.Query.sort([:priority, :inserted_at])
        |> Ash.read!(actor: current_user, tenant: tenant_id)
        |> apply_filters(filters)
        |> length()
      rescue
        _ -> 0
      end

    total_pages = ceil(total_count / per_page)

    socket
    |> stream(:tests, tests, reset: true)
    |> assign(:total_count, total_count)
    |> assign(:displayed_count, length(tests))
    |> assign(:total_pages, total_pages)
  end

  defp build_query(_filters, _tenant_id, _current_user) do
    # For now, return nil - filters will be applied in memory
    nil
  end

  defp apply_filters(tests, filters) do
    tests
    |> filter_by_search(filters["all"])
    |> filter_by_name(filters["name"])
    |> filter_by_type(filters["type"])
    |> filter_by_enabled(filters["enabled"])
  end

  defp filter_by_search(tests, nil), do: tests
  defp filter_by_search(tests, ""), do: tests

  defp filter_by_search(tests, search) do
    search_term = String.downcase(search)

    Enum.filter(tests, fn test ->
      String.contains?(String.downcase(test.name || ""), search_term) ||
        String.contains?(String.downcase(test.description || ""), search_term)
    end)
  end

  defp filter_by_name(tests, nil), do: tests
  defp filter_by_name(tests, ""), do: tests

  defp filter_by_name(tests, name) do
    name_term = String.downcase(name)

    Enum.filter(tests, fn test ->
      String.contains?(String.downcase(test.name || ""), name_term) ||
        String.contains?(String.downcase(test.description || ""), name_term)
    end)
  end

  defp filter_by_type(tests, "all"), do: tests

  defp filter_by_type(tests, type) when type in ["mock", "assert"] do
    type_atom = String.to_existing_atom(type)
    Enum.filter(tests, fn test -> test.type == type_atom end)
  end

  defp filter_by_type(tests, _), do: tests

  defp filter_by_enabled(tests, "all"), do: tests

  defp filter_by_enabled(tests, "enabled") do
    Enum.filter(tests, fn test -> test.enabled == true end)
  end

  defp filter_by_enabled(tests, "disabled") do
    Enum.filter(tests, fn test -> test.enabled == false end)
  end

  defp filter_by_enabled(tests, _), do: tests

  defp count_active_filters(filters) do
    Enum.count(filters, fn {key, value} ->
      key not in ["row_limit"] and
        value not in [nil, "", "all", []]
    end)
  end

  defp get_row_limit(filters) do
    case filters["row_limit"] do
      nil -> 100
      "" -> 100
      limit -> String.to_integer(limit)
    end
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
    case condition["type"] do
      "header" ->
        "Header: #{condition["field"]} #{condition["operator"]} #{condition["value"]}"

      "path" ->
        "Path #{condition["operator"] || "matches"} #{condition["pattern"]}"

      "method" ->
        "Method = #{condition["value"]}"

      "protocol" ->
        "Protocol = #{condition["value"]}"

      "query" ->
        "Query: #{condition["field"]} #{condition["operator"]} #{condition["value"]}"

      "port" ->
        "Port #{condition["operator"] || "="} #{condition["value"]}"

      _ ->
        "#{condition["type"] || "unknown"}: #{condition["value"] || condition["pattern"] || ""}"
    end
  end

  def format_condition(_), do: "Invalid condition"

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
      # Query test executions - get last 10 regardless of time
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
    case assertion["type"] do
      "status_code" ->
        operator = assertion["operator"] || "equals"
        value = assertion["value"]
        "#{operator} #{value}"

      "response_time" ->
        operator = assertion["operator"] || "less_than"
        value = assertion["value"]
        "#{operator} #{value}ms"

      "response_header" ->
        header = assertion["header_name"] || "unknown"
        operator = assertion["operator"] || "equals"
        value = assertion["value"]
        "#{header} #{operator} #{value}"

      "response_body" ->
        operator = assertion["operator"] || "contains"
        value = assertion["value"] || ""
        value_str = if is_binary(value), do: value, else: inspect(value)

        truncated =
          if String.length(value_str) > 100 do
            String.slice(value_str, 0, 100) <> "..."
          else
            value_str
          end

        "#{operator} #{truncated}"

      "request_body" ->
        operator = assertion["operator"] || "contains"
        value = assertion["value"] || ""
        value_str = if is_binary(value), do: value, else: inspect(value)

        truncated =
          if String.length(value_str) > 100 do
            String.slice(value_str, 0, 100) <> "..."
          else
            value_str
          end

        "#{operator} #{truncated}"

      _ ->
        assertion["value"] || assertion["expected"] || ""
    end
  end
end
