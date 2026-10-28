defmodule AlterneraProxyWeb.Admin.TenantsTab do
  @moduledoc """
  Tenants management tab for Admin.
  Handles tenant search, creation, and sorting.
  """
  use AlterneraProxyWeb, :live_component
  require Logger
  require Ash.Query
  import AlterneraProxyWeb.NotificationHelpers

  alias AlterneraProxy.Accounts.{Tenant, UserTenantMembership}
  alias AlterneraProxyWeb.Live.Shared.Pagination

  @page_size 20

  # The headers that sort. `AdminLive` reads `tenant_sort_by` back from the URL
  # against the same list.
  @sort_fields ~w(name inserted_at)a

  @doc "The fields the table sorts by, as atoms."
  def sort_fields, do: @sort_fields

  @impl true
  def mount(socket) do
    {:ok, socket |> assign(:initialized, false) |> assign(:list_loading, false)}
  end

  @impl true
  # Called exclusively by palette_create_tenant via send_update/3 — not a normal update cycle.
  # Pattern-matched on :show_create_modal only; no map_size guard so the clause is robust
  # to Phoenix adding internal keys to the assigns map in future versions.
  def update(%{show_create_modal: true}, socket) do
    {:ok, open_create_tenant_modal(socket)}
  end

  # The first page, read after the connected mount's first render
  # (start_initial_load/1). A load that ran in between answered it already.
  def update(%{initial_load: true}, socket) do
    if socket.assigns.list_loading,
      do: {:ok, load_tenants(socket)},
      else: {:ok, socket}
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign(:current_user, assigns.current_user)
      |> assign(:timezone, assigns.timezone)
      |> assign(:query_string, assigns[:query_string] || "")
      |> maybe_initialize(assigns)

    {:ok, socket}
  end

  defp maybe_initialize(socket, assigns) do
    if socket.assigns.initialized do
      socket
      |> maybe_update_from_params(assigns)
    else
      socket
      |> assign(:initialized, true)
      |> stream(:tenants, [])
      |> assign(:tenant_search, assigns[:tenant_search] || "")
      |> assign(:tenant_sort_field, assigns[:tenant_sort_field] || :inserted_at)
      |> assign(:tenant_sort_direction, assigns[:tenant_sort_direction] || :desc)
      |> assign(:show_add_tenant_modal, false)
      |> assign(:tenant_form, %{"name" => ""})
      |> assign(:tenant_error, nil)
      |> assign(:filters_collapsed, assigns[:filters_collapsed] || false)
      |> assign(:current_page, assigns[:tenant_page] || 1)
      |> assign(:url_page, assigns[:tenant_page] || 1)
      |> assign(:per_page, @page_size)
      |> assign(:total_count, 0)
      |> assign(:total_pages, 1)
      |> assign(:displayed_count, 0)
      |> start_initial_load()
    end
  end

  # LiveView renders a page twice, for the HTML and again on the socket, and
  # the two share nothing. The page is read once: the dead render shows the
  # loading state, and the connected mount sends itself `initial_load` so its
  # first reply goes out without waiting for the queries.
  defp start_initial_load(socket) do
    if connected?(socket), do: send_update(socket.assigns.myself, %{initial_load: true})
    assign(socket, :list_loading, true)
  end

  # The parent re-renders the tab on every patch; only a change to what the
  # URL says about this table reloads it.
  defp maybe_update_from_params(socket, assigns) do
    incoming = %{
      tenant_search: assigns[:tenant_search] || socket.assigns.tenant_search,
      tenant_sort_field: assigns[:tenant_sort_field] || socket.assigns.tenant_sort_field,
      tenant_sort_direction:
        assigns[:tenant_sort_direction] || socket.assigns.tenant_sort_direction,
      url_page: assigns[:tenant_page] || 1
    }

    if incoming == Map.take(socket.assigns, Map.keys(incoming)) do
      socket
    else
      socket
      |> assign(incoming)
      |> assign(:current_page, incoming.url_page)
      |> load_tenants()
    end
  end

  defp open_create_tenant_modal(socket) do
    socket
    |> assign(:show_add_tenant_modal, true)
    |> assign(:tenant_form, %{"name" => ""})
    |> assign(:tenant_error, nil)
  end

  # The filter form's change event carries the field by its name; the input's
  # own phx-keyup carries it as `value`. Typing fires both.
  @impl true
  def handle_event("search_tenants", %{"tenant_search" => query}, socket) do
    do_search_tenants(query, socket)
  end

  def handle_event("search_tenants", %{"value" => query}, socket) do
    do_search_tenants(query, socket)
  end

  @impl true
  def handle_event("clear_tenant_filters", _params, socket) do
    do_search_tenants("", socket)
  end

  @impl true
  def handle_event("toggle_filters", _params, socket) do
    new_collapsed = !socket.assigns.filters_collapsed
    send(self(), {:update_tenant_filters_collapsed, new_collapsed})
    {:noreply, assign(socket, :filters_collapsed, new_collapsed)}
  end

  # One event for previous/next/goto, like every other paginated table. The
  # requested page is clamped to the last real page inside load_tenants/1,
  # which is the only place that knows how many rows there are.
  @impl true
  def handle_event("page_change", %{"page" => page}, socket) do
    socket =
      socket
      |> assign(:current_page, Pagination.parse_page(page))
      |> load_tenants()
      |> notify_page_changed()

    {:noreply, socket}
  end

  @impl true
  def handle_event("sort_tenants", %{"field" => field, "direction" => direction}, socket) do
    case parse_sort(field, direction) do
      {:ok, sort_field, sort_direction} ->
        send(self(), {:update_tenant_sort, field, direction})

        # Sorted here rather than on the round trip through the URL, so the
        # patch that follows finds the table already in this state and does
        # not read it a second time.
        socket =
          socket
          |> assign(:tenant_sort_field, sort_field)
          |> assign(:tenant_sort_direction, sort_direction)
          |> assign(:current_page, 1)
          |> assign(:url_page, 1)
          |> load_tenants()

        {:noreply, socket}

      :error ->
        Logger.warning("Ignoring tenant sort on #{inspect(field)} #{inspect(direction)}")
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("show_create_tenant_modal", _params, socket) do
    {:noreply, open_create_tenant_modal(socket)}
  end

  @impl true
  def handle_event("hide_create_tenant_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_tenant_modal, false)
      |> assign(:tenant_form, %{"name" => ""})
      |> assign(:tenant_error, nil)

    {:noreply, socket}
  end

  @impl true
  def handle_event("create_tenant", %{"tenant" => tenant_params}, socket) do
    current_user = socket.assigns.current_user

    create_params = %{name: tenant_params["name"]}

    # Without advanced retention the interval is forced to weekly at read
    # time and cannot be changed later, so do not store a choice that would
    # only mislead.
    create_params =
      case tenant_params["partition_interval"] do
        interval when interval in ["day", "week", "month"] ->
          if AlterneraProxy.Licensing.feature_enabled?(:advanced_retention) do
            Map.put(create_params, :partition_interval, String.to_existing_atom(interval))
          else
            create_params
          end

        _ ->
          create_params
      end

    result =
      Tenant
      |> Ash.Changeset.for_create(:create, create_params)
      |> Ash.create(actor: current_user)

    case result do
      {:ok, _tenant} ->
        socket =
          socket
          |> assign(:show_add_tenant_modal, false)
          |> assign(:tenant_form, %{"name" => ""})
          |> assign(:tenant_error, nil)
          |> notify_success("Tenant created successfully")
          |> load_tenants()

        {:noreply, socket}

      {:error, %Ash.Error.Forbidden{} = error} ->
        Logger.warning(
          "Unauthorized tenant creation attempt by #{current_user.id}: #{inspect(error)}"
        )

        {:noreply, notify_error(socket, "You don't have permission to create tenants")}

      {:error, error} ->
        Logger.error("Failed to create tenant: #{inspect(error)}")
        error_message = format_ash_error(error, "Failed to create tenant")
        {:noreply, assign(socket, :tenant_error, error_message)}
    end
  end

  # Private helpers

  defp do_search_tenants(query, socket) do
    # The parent writes the search to the URL and drops the page with it.
    send(self(), {:update_tenant_search, query})

    socket =
      socket
      |> assign(:tenant_search, query)
      |> assign(:current_page, 1)
      |> assign(:url_page, 1)
      |> load_tenants()

    {:noreply, socket}
  end

  # The page lives in the URL like the search and the sort, so a reload or a
  # shared link lands on it. Read back after `load_tenants/1` has clamped it;
  # page 1 is the default and leaves the URL.
  defp notify_page_changed(socket) do
    page = socket.assigns.current_page
    send(self(), {:update_tenant_page, page})
    assign(socket, :url_page, page)
  end

  defp parse_sort(field, direction) when direction in ["asc", "desc"] do
    case Enum.find(@sort_fields, &(Atom.to_string(&1) == field)) do
      nil -> :error
      sort_field -> {:ok, sort_field, String.to_existing_atom(direction)}
    end
  end

  defp parse_sort(_field, _direction), do: :error

  defp load_tenants(socket) do
    socket = assign(socket, :list_loading, false)
    sort_field = socket.assigns.tenant_sort_field
    sort_direction = socket.assigns.tenant_sort_direction
    per_page = socket.assigns.per_page
    current_user = socket.assigns.current_user

    base_query =
      Tenant
      |> Ash.Query.new()
      |> maybe_filter_tenants(socket.assigns.tenant_search)

    # Get total count first
    total_count =
      case Ash.count(base_query, actor: current_user) do
        {:ok, count} ->
          count

        {:error, %Ash.Error.Forbidden{}} ->
          0

        {:error, error} ->
          Logger.warning("Failed to count tenants: #{inspect(error)}")
          0
      end

    # Clamp before reading: a page number left over from before a delete would
    # otherwise offset past the end and render an empty table.
    total_pages = Pagination.total_pages(total_count, per_page)
    page = socket.assigns.current_page |> Pagination.parse_page() |> min(total_pages)

    # Then get paginated results with only needed fields
    query =
      base_query
      |> Ash.Query.select([:id, :name, :disabled, :inserted_at])
      # The id tiebreaker makes the order total: inserted_at has whole-second
      # resolution, so rows created in the same second tie, and without it
      # Postgres may hand a tied row to two pages and skip another.
      |> Ash.Query.sort([{sort_field, sort_direction}, {:id, :asc}])
      |> Ash.Query.offset(Pagination.offset(page, per_page))
      |> Ash.Query.limit(per_page)

    tenants =
      case Ash.read(query, actor: current_user) do
        {:ok, tenants} ->
          # Batch query for member counts - single query instead of N+1
          tenant_ids = Enum.map(tenants, & &1.id)
          member_counts = get_member_counts_for_tenants(tenant_ids, current_user)

          Enum.map(tenants, fn tenant ->
            Map.put(tenant, :member_count, Map.get(member_counts, tenant.id, 0))
          end)

        {:error, %Ash.Error.Forbidden{}} ->
          Logger.warning("Unauthorized attempt to list tenants by #{current_user.id}")
          []

        {:error, error} ->
          Logger.error("Failed to load tenants: #{inspect(error)}")
          []
      end

    displayed_count = length(tenants)

    socket
    |> stream(:tenants, tenants, reset: true)
    |> assign(:current_page, page)
    |> assign(:displayed_count, displayed_count)
    |> assign(:total_count, total_count)
    |> assign(:total_pages, total_pages)
  end

  # Batch query for member counts - avoids N+1 queries
  defp get_member_counts_for_tenants([], _actor), do: %{}

  defp get_member_counts_for_tenants(tenant_ids, actor) do
    query =
      UserTenantMembership
      |> Ash.Query.filter(tenant_id in ^tenant_ids and disabled == false)
      |> Ash.Query.select([:tenant_id])

    case Ash.read(query, actor: actor) do
      {:ok, memberships} ->
        Enum.reduce(memberships, %{}, fn m, acc ->
          Map.update(acc, m.tenant_id, 1, &(&1 + 1))
        end)

      {:error, error} ->
        Logger.error("Failed to count members for tenants: #{inspect(error)}")
        %{}
    end
  end

  defp maybe_filter_tenants(query, ""), do: query

  defp maybe_filter_tenants(query, search) do
    search_pattern = "%#{search}%"
    Ash.Query.filter(query, ilike(name, ^search_pattern))
  end

  defp format_ash_error(%Ash.Error.Invalid{errors: errors}, _default) do
    Enum.map_join(errors, ", ", &format_single_ash_error/1)
  end

  defp format_ash_error(_error, default), do: default

  defp format_single_ash_error(%Ash.Error.Changes.InvalidAttribute{message: msg}), do: msg

  defp format_single_ash_error(%Ash.Error.Changes.Required{field: field}),
    do: "#{field} is required"

  defp format_single_ash_error(error), do: Exception.message(error)
end
