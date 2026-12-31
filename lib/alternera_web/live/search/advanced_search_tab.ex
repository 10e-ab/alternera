defmodule AlterneraWeb.Search.AdvancedSearchTab do
  @moduledoc """
  Advanced search query builder panel for Search.
  Handles query builder UI, conditions/groups, and saved searches.
  """
  use AlterneraWeb, :live_component
  require Logger

  alias Alternera.Search.{QueryHelper, SavedSearch}
  alias Alternera.TenantFeatures
  alias AlterneraWeb.Filters.FilterField
  alias AlterneraWeb.Search.TimeRangeFilters

  import AlterneraWeb.Components.AdvancedSearch
  import AlterneraWeb.Components.SearchTiming
  import AlterneraWeb.Components.SearchStatus

  @impl true
  def mount(socket) do
    {:ok, assign(socket, :initialized, false)}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:target, assigns.target)
      |> assign(:dom_prefix, Map.get(assigns, :dom_prefix, ""))
      |> assign(:query_structure, assigns.query_structure)
      |> assign(:filters, assigns.filters)
      |> assign(:search_filters_collapsed, assigns.search_filters_collapsed)
      |> assign(:timezone, assigns.timezone)
      |> assign(:displayed_count, assigns.displayed_count)
      |> assign(:total_count, assigns.total_count)
      |> assign(:timeline_loading, assigns.timeline_loading)
      |> assign(:search_loading, assigns[:search_loading] || false)
      |> assign(:current_saved_search, assigns.current_saved_search)
      |> assign(:query_modified, assigns.query_modified)
      |> assign(:table_layout, assigns[:table_layout])
      |> assign(:saved_searches, assigns.saved_searches)
      |> assign(
        :show_save_dialog,
        if(socket.assigns[:initialized],
          do: socket.assigns.show_save_dialog,
          else: assigns.show_save_dialog
        )
      )
      |> assign(
        :show_load_dialog,
        if(socket.assigns[:initialized],
          do: socket.assigns.show_load_dialog,
          else: assigns.show_load_dialog
        )
      )
      |> assign(:save_form, assigns.save_form)
      |> assign(:current_user, assigns.current_user)
      |> assign(:current_tenant_id, assigns.current_tenant_id)
      |> assign(:fields, offered_fields(assigns.target, assigns.current_tenant_id))
      |> assign(:filter_errors, assigns[:filter_errors] || %{})
      |> assign(:chunked_search_active, assigns[:chunked_search_active] || false)
      |> assign(:rows_scanned, assigns[:rows_scanned] || 0)
      |> assign(:accumulated_count, assigns[:accumulated_count] || 0)
      |> assign(:scan_complete, assigns[:scan_complete] || false)
      |> assign(:search_elapsed_ms, assigns[:search_elapsed_ms])
      |> assign(:timeline_elapsed_ms, assigns[:timeline_elapsed_ms])
      |> assign(:timeline_pending, assigns[:timeline_pending] || false)
      |> assign(:initialized, true)

    {:ok, socket}
  end

  # A tenant with the simulator off sees nothing of it, its search field included.
  defp offered_fields(target, tenant_id) do
    fields = target.catalogue().supported_fields()

    if is_binary(tenant_id) and TenantFeatures.on?(tenant_id, :simulator),
      do: fields,
      else: Map.delete(fields, "simulation_run_id")
  end

  # Search mode toggle
  @impl true
  def handle_event("toggle_search_mode", _params, socket) do
    send(self(), :toggle_search_mode)
    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_advanced_search", _params, socket) do
    send(self(), :toggle_advanced_search)
    {:noreply, socket}
  end

  # Query structure events - forward to parent
  @impl true
  def handle_event("add_condition", %{"path" => path}, socket) do
    query = socket.assigns.query_structure

    updated_query =
      QueryHelper.add_condition(query, path, socket.assigns.target.catalogue().default_field())

    send(self(), {:update_query_structure, updated_query})

    socket =
      socket |> assign(:query_structure, updated_query) |> push_event("focus_last_condition", %{})

    {:noreply, socket}
  end

  @impl true
  def handle_event("remove_condition", %{"path" => path, "index" => index_str}, socket) do
    query = socket.assigns.query_structure
    index = String.to_integer(index_str)
    updated_query = QueryHelper.remove_condition(query, path, index)
    send(self(), {:update_query_structure, updated_query})
    {:noreply, assign(socket, :query_structure, updated_query)}
  end

  @impl true
  def handle_event("update_condition_field", params, socket) do
    path = params["path"]
    index_str = params["index"]
    field = params["field"] || ""

    query = socket.assigns.query_structure
    index = String.to_integer(index_str)

    updated_query =
      QueryHelper.update_condition_field(
        query,
        path,
        index,
        field,
        socket.assigns.target.catalogue()
      )

    send(self(), {:update_query_structure, updated_query})
    {:noreply, assign(socket, :query_structure, updated_query)}
  end

  @impl true
  def handle_event("update_condition_operator", params, socket) do
    path = params["path"]
    index_str = params["index"]
    operator = params["operator"] || ""

    query = socket.assigns.query_structure
    index = String.to_integer(index_str)
    updated_query = QueryHelper.update_condition_operator(query, path, index, operator)

    send(self(), {:update_query_structure, updated_query})
    {:noreply, assign(socket, :query_structure, updated_query)}
  end

  @impl true
  def handle_event("update_condition_value", params, socket) do
    path = params["path"]
    index_str = params["index"]

    value =
      cond do
        Map.has_key?(params, "key") or Map.has_key?(params, "value_field") ->
          key = params["key"] || ""
          val = params["value_field"] || ""

          if key != "" or val != "" do
            %{"key" => key, "value" => val}
          else
            ""
          end

        is_list(params["value"]) ->
          Enum.join(params["value"], ",")

        is_binary(params["value"]) ->
          params["value"]

        true ->
          ""
      end

    query = socket.assigns.query_structure
    index = String.to_integer(index_str)
    updated_query = QueryHelper.update_condition_value(query, path, index, value)

    send(self(), {:update_query_structure, updated_query})
    {:noreply, assign(socket, :query_structure, updated_query)}
  end

  @impl true
  def handle_event("toggle_combinator", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_combinator(query, path)
    send(self(), {:update_query_structure, updated_query})
    {:noreply, assign(socket, :query_structure, updated_query)}
  end

  @impl true
  def handle_event("toggle_group_not", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_group_not(query, path)
    send(self(), {:update_query_structure, updated_query})
    {:noreply, assign(socket, :query_structure, updated_query)}
  end

  @impl true
  def handle_event("toggle_condition_enabled", %{"path" => path, "index" => index_str}, socket) do
    index = String.to_integer(index_str)
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_condition_enabled(query, path, index)
    send(self(), {:update_query_structure, updated_query})
    {:noreply, assign(socket, :query_structure, updated_query)}
  end

  @impl true
  def handle_event("toggle_group_enabled", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_group_enabled(query, path)
    send(self(), {:update_query_structure, updated_query})
    {:noreply, assign(socket, :query_structure, updated_query)}
  end

  @impl true
  def handle_event("add_group", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.add_group(query, path)
    send(self(), {:update_query_structure, updated_query})
    {:noreply, assign(socket, :query_structure, updated_query)}
  end

  @impl true
  def handle_event("remove_group", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.remove_group(query, path)
    send(self(), {:update_query_structure, updated_query})
    {:noreply, assign(socket, :query_structure, updated_query)}
  end

  @impl true
  def handle_event("clear_advanced_query", _, socket) do
    updated_query = QueryHelper.default_query()
    send(self(), {:update_query_structure, updated_query})
    {:noreply, assign(socket, :query_structure, updated_query)}
  end

  @impl true
  def handle_event(
        "reorder_condition",
        %{"path" => path, "from_index" => from_idx, "to_index" => to_idx},
        socket
      ) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.reorder_condition(query, path, from_idx, to_idx)
    send(self(), {:update_query_structure, updated_query})
    {:noreply, assign(socket, :query_structure, updated_query)}
  end

  @impl true
  def handle_event(
        "move_condition",
        %{
          "from_path" => from_path,
          "to_path" => to_path,
          "from_index" => from_idx,
          "to_index" => to_idx
        },
        socket
      ) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.move_condition(query, from_path, to_path, from_idx, to_idx)
    send(self(), {:update_query_structure, updated_query})
    {:noreply, assign(socket, :query_structure, updated_query)}
  end

  @impl true
  def handle_event("prevent_submit", _params, socket) do
    {:noreply, socket}
  end

  # Filter form events
  @impl true
  def handle_event("update_filters", %{"filters" => filters}, socket) do
    # Merge into existing filters so partial forms (e.g. collapsed date form) don't lose other
    # filter values like time_range.
    merged =
      TimeRangeFilters.merge(socket.assigns.filters, SafeParams.drop_unused_markers(filters))

    send(self(), {:update_advanced_filters, merged})

    {:noreply,
     socket
     |> assign(:filters, merged)}
  end

  @impl true
  def handle_event("time_range_changed", %{"filters" => filters}, socket) do
    {updated_filters, search?} =
      TimeRangeFilters.range_changed(socket.assigns.filters, filters, socket.assigns.timezone)

    send(self(), {:update_advanced_filters, updated_filters})
    if search?, do: send(self(), :advanced_search)

    {:noreply, assign(socket, :filters, updated_filters)}
  end

  @impl true
  def handle_event("advanced_search", _, socket) do
    send(self(), :advanced_search)
    {:noreply, socket}
  end

  # Saved Searches events
  @impl true
  def handle_event("show_save_dialog", _, socket) do
    form_data =
      if socket.assigns.current_saved_search do
        %{
          "name" => socket.assigns.current_saved_search.name,
          "description" => socket.assigns.current_saved_search.description || ""
        }
      else
        %{"name" => "", "description" => ""}
      end

    {:noreply,
     socket
     |> assign(:show_save_dialog, true)
     |> assign(:save_form, to_form(form_data))}
  end

  @impl true
  def handle_event("hide_save_dialog", _, socket) do
    {:noreply, assign(socket, :show_save_dialog, false)}
  end

  @impl true
  def handle_event("show_load_dialog", _, socket) do
    {:noreply, assign(socket, :show_load_dialog, true)}
  end

  @impl true
  def handle_event("hide_load_dialog", _, socket) do
    {:noreply, assign(socket, :show_load_dialog, false)}
  end

  @impl true
  def handle_event("save_search", params, socket) do
    %{"name" => name, "description" => description} = params

    # Only allow shared searches on PRO with multi_tenant enabled
    shared =
      params["shared"] == "true" and
        Alternera.Licensing.feature_enabled?(:multi_tenant)

    tenant_id =
      socket.assigns[:current_tenant_id] || socket.assigns.current_user.current_tenant_id

    user_id = socket.assigns.current_user.id

    table_layout_id = linked_table_layout_id(socket.assigns, params)

    result =
      if socket.assigns.current_saved_search do
        attrs = %{
          name: name,
          description: description,
          query_structure: socket.assigns.query_structure,
          search_mode: "advanced",
          search_type: socket.assigns.target.id(),
          simple_query: nil,
          shared: shared,
          table_layout_id: table_layout_id
        }

        SavedSearch.update(socket.assigns.current_saved_search, attrs,
          actor: socket.assigns.current_user,
          tenant: tenant_id
        )
      else
        attrs = %{
          name: name,
          description: description,
          query_structure: socket.assigns.query_structure,
          search_mode: "advanced",
          search_type: socket.assigns.target.id(),
          simple_query: nil,
          tenant_id: tenant_id,
          user_id: user_id,
          shared: shared,
          table_layout_id: table_layout_id
        }

        SavedSearch.create(attrs, actor: socket.assigns.current_user, tenant: tenant_id)
      end

    case result do
      {:ok, saved_search} ->
        send(self(), {:saved_search_updated, saved_search})

        {:noreply,
         socket
         |> assign(:current_saved_search, saved_search)
         |> assign(:query_modified, false)
         |> assign(:show_save_dialog, false)}

      {:error, error} ->
        Logger.error("Failed to save search: #{inspect(error)}")
        send(self(), {:notify_error, "Failed to save search"})
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("load_search", %{"id" => id}, socket) do
    case Ash.get(SavedSearch, id,
           actor: socket.assigns.current_user,
           tenant: socket.assigns.current_tenant_id
         ) do
      {:ok, saved_search} ->
        send(self(), {:load_saved_search, saved_search})
        {:noreply, assign(socket, :show_load_dialog, false)}

      {:error, error} ->
        Logger.error("Failed to load search: #{inspect(error)}")
        send(self(), {:notify_error, "Failed to load search"})
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("delete_search", %{"id" => id}, socket) do
    case Ash.get(SavedSearch, id,
           actor: socket.assigns.current_user,
           tenant: socket.assigns.current_tenant_id
         ) do
      {:ok, saved_search} ->
        case SavedSearch.destroy(saved_search,
               actor: socket.assigns.current_user,
               tenant: socket.assigns.current_tenant_id
             ) do
          :ok ->
            send(self(), {:saved_search_deleted, id})

            current_saved_search =
              if socket.assigns.current_saved_search &&
                   socket.assigns.current_saved_search.id == id do
                nil
              else
                socket.assigns.current_saved_search
              end

            saved_searches =
              Enum.reject(socket.assigns.saved_searches, &(&1.id == id))

            {:noreply,
             socket
             |> assign(:current_saved_search, current_saved_search)
             |> assign(:saved_searches, saved_searches)}

          {:error, error} ->
            Logger.error("Failed to delete search: #{inspect(error)}")
            send(self(), {:notify_error, "Failed to delete search"})
            {:noreply, socket}
        end

      {:error, error} ->
        Logger.error("Failed to find search to delete: #{inspect(error)}")
        send(self(), {:notify_error, "Failed to find search"})
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("new_search", _, socket) do
    updated_query = QueryHelper.default_query()
    send(self(), {:new_saved_search, updated_query})

    {:noreply,
     socket
     |> assign(:current_saved_search, nil)
     |> assign(:query_modified, false)
     |> assign(:query_structure, updated_query)}
  end

  # The layout the saved search opens with, linked (a later edit to the
  # layout shows in the search): the one on screen, else the one it already
  # links, unless the user unticked it. Saving on the built-in columns, or
  # while the linked layout cannot be read, keeps the link it had.
  defp linked_table_layout_id(assigns, params) do
    if params["link_table_layout"] == "true" do
      case assigns[:table_layout] do
        %{id: id} -> id
        nil -> assigns.current_saved_search && assigns.current_saved_search.table_layout_id
      end
    end
  end
end
