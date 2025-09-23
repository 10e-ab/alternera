defmodule ReactiveProxyWeb.TestsLive do
  @moduledoc """
  LiveView for managing tests (mocks and assertions).
  """

  use ReactiveProxyWeb, :live_view
  require Logger
  import ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxy.Testing.Test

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
      |> assign(:tenant_id, tenant_id)
      |> assign(:total_count, 0)
      |> assign(:displayed_count, 0)
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:active_filter_count, 0)
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:current_page, 1)
      |> assign(:per_page, get_row_limit(initial_filters))
      |> assign(:total_pages, 0)
      |> stream(:tests, [], reset: true)
      |> load_tests()

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _url, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :edit, %{"id" => id}) do
    try do
      test = Test.read!(id, actor: socket.assigns.current_user, tenant: socket.assigns.tenant_id)

      socket
      |> assign(:page_title, "Edit Test")
      |> assign(:selected_test, test)
      |> assign(:show_editor, true)
    rescue
      _ ->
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
      conditions: [],
      assertions: []
    })
    |> assign(:show_editor, true)
  end

  defp apply_action(socket, :index, _params) do
    socket
    |> assign(:page_title, "Tests")
    |> assign(:selected_test, nil)
    |> assign(:show_editor, false)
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

    case Test.read!(test_id, actor: current_user, tenant: tenant_id) do
      test ->
        case Test.update!(test, %{enabled: !test.enabled}, actor: current_user, tenant: tenant_id) do
          _updated_test ->
            socket =
              socket
              |> notify_success("Test #{if(!test.enabled, do: "enabled", else: "disabled")}")
              |> load_tests()

            {:noreply, socket}
        end
    end
  rescue
    _ ->
      socket = notify_error(socket, "Test not found or update failed")
      {:noreply, socket}
  end

  def handle_event("delete_test", %{"test-id" => test_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    case Test.destroy!(test_id, actor: current_user, tenant: tenant_id) do
      :ok ->
        socket =
          socket
          |> notify_success("Test deleted")
          |> load_tests()

        {:noreply, socket}
    end
  rescue
    _ ->
      socket = notify_error(socket, "Failed to delete test")
      {:noreply, socket}
  end

  def handle_event("toggle_expand", %{"test-id" => test_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows

    updated_expanded =
      if MapSet.member?(expanded_rows, test_id) do
        MapSet.delete(expanded_rows, test_id)
      else
        MapSet.put(expanded_rows, test_id)
      end

    {:noreply, assign(socket, :expanded_rows, updated_expanded)}
  end

  def handle_event("close_editor", _, socket) do
    socket =
      socket
      |> assign(:show_editor, false)
      |> assign(:selected_test, nil)
      |> push_patch(to: ~p"/tests")

    {:noreply, socket}
  end

  def handle_event("save_test", %{"test" => test_params}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id
    selected_test = socket.assigns.selected_test

    # Prepare test params
    test_params = prepare_test_params(test_params, tenant_id)

    result =
      if selected_test && Map.has_key?(selected_test, :id) do
        Test.update!(selected_test.id, test_params, actor: current_user, tenant: tenant_id)
      else
        Test.create!(Map.put(test_params, :tenant_id, tenant_id),
          actor: current_user,
          tenant: tenant_id
        )
      end

    case result do
      test when not is_nil(test) ->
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
          |> push_patch(to: ~p"/tests")

        {:noreply, socket}
    end
  rescue
    error ->
      Logger.error("Failed to save test: #{inspect(error)}")
      socket = notify_error(socket, "Failed to save test")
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

  def handle_info({:test_canceled}, socket) do
    socket =
      socket
      |> assign(:show_editor, false)
      |> assign(:selected_test, nil)

    {:noreply, socket}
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

    tests =
      try do
        Test.list_by_priority!(
          actor: current_user,
          tenant: tenant_id
        )
        |> apply_filters(filters)
        |> Enum.slice(offset, per_page)
      rescue
        _ -> []
      end

    # Get total count
    total_count =
      try do
        Test.list_by_priority!(
          actor: current_user,
          tenant: tenant_id
        )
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
        String.contains?(String.downcase(test.description || ""), search_term) ||
        String.contains?(String.downcase(test.url || ""), search_term)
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

  defp prepare_test_params(params, tenant_id) do
    params
    |> Map.put("tenant_id", tenant_id)
    |> Map.update("enabled", true, fn v -> v == "true" end)
    |> Map.update("priority", 100, &String.to_integer/1)
    |> Map.update("status_code", 200, &String.to_integer/1)
    |> Map.update("response_delay_ms", 0, &String.to_integer/1)
    |> decode_json_fields()
  end

  defp decode_json_fields(params) do
    params
    |> Map.update("response_headers", %{}, &decode_json/1)
    |> Map.update("conditions", [], &decode_json/1)
    |> Map.update("assertions", [], &decode_json/1)
  end

  defp decode_json(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> decoded
      _ -> %{}
    end
  end

  defp decode_json(value), do: value
end
