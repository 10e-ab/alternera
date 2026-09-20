defmodule ReactiveProxyWeb.Admin.UsersTab do
  @moduledoc """
  Users management tab for Admin.
  Handles user search, creation, and sorting.
  """
  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query
  import ReactiveProxyWeb.NotificationHelpers

  alias ReactiveProxy.Accounts.User
  alias ReactiveProxyWeb.Live.Shared.Pagination

  @page_size 20

  @impl true
  def mount(socket) do
    {:ok, assign(socket, :initialized, false)}
  end

  @impl true
  # Called exclusively by palette_create_user via send_update/3 — not a normal update cycle.
  # Pattern-matched on :show_create_modal only; no map_size guard so the clause is robust
  # to Phoenix adding internal keys to the assigns map in future versions.
  def update(%{show_create_modal: true}, socket) do
    {:ok, open_create_user_modal(socket)}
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
      # Handle URL param updates
      socket
      |> maybe_update_from_params(assigns)
    else
      socket
      |> assign(:initialized, true)
      # Read once per tab mount, never per row: with email off nothing is
      # ever confirmed, so the "Email Confirmed" column would only mislead.
      |> assign(:email_enabled, ReactiveProxy.SystemSettings.email_enabled?())
      |> stream(:users, [])
      |> assign(:user_search, assigns[:user_search] || "")
      |> assign(:user_sort_field, assigns[:user_sort_field] || :inserted_at)
      |> assign(:user_sort_direction, assigns[:user_sort_direction] || :desc)
      |> assign(:show_add_user_modal, false)
      |> assign(:user_form, %{
        "email" => "",
        "name" => "",
        "password" => "",
        "password_confirmation" => ""
      })
      |> assign(:user_error, nil)
      |> assign(:filters_collapsed, assigns[:filters_collapsed] || false)
      |> assign(:current_page, 1)
      |> assign(:per_page, @page_size)
      |> assign(:total_count, 0)
      |> assign(:total_pages, 1)
      |> load_users()
    end
  end

  defp maybe_update_from_params(socket, assigns) do
    search_changed = assigns[:user_search] != socket.assigns.user_search
    sort_field_changed = assigns[:user_sort_field] != socket.assigns.user_sort_field
    sort_dir_changed = assigns[:user_sort_direction] != socket.assigns.user_sort_direction

    if search_changed || sort_field_changed || sort_dir_changed do
      socket
      |> assign(:user_search, assigns[:user_search] || socket.assigns.user_search)
      |> assign(:user_sort_field, assigns[:user_sort_field] || socket.assigns.user_sort_field)
      |> assign(
        :user_sort_direction,
        assigns[:user_sort_direction] || socket.assigns.user_sort_direction
      )
      |> assign(:current_page, 1)
      |> load_users()
    else
      socket
    end
  end

  defp open_create_user_modal(socket) do
    socket
    |> assign(:show_add_user_modal, true)
    |> assign(:user_form, %{
      "email" => "",
      "name" => "",
      "password" => "",
      "password_confirmation" => ""
    })
    |> assign(:user_error, nil)
  end

  @impl true
  def handle_event("search_users", %{"user_search" => query}, socket) do
    do_search_users(query, socket)
  end

  # Handle phx-keyup event format which sends %{"value" => value}
  @impl true
  def handle_event("search_users", %{"value" => query}, socket) do
    do_search_users(query, socket)
  end

  @impl true
  def handle_event("clear_user_filters", _params, socket) do
    send(self(), {:update_user_search, ""})

    socket =
      socket
      |> assign(:user_search, "")
      |> assign(:current_page, 1)
      |> load_users()

    {:noreply, socket}
  end

  # One event for previous/next/goto, like every other paginated table. The
  # requested page is clamped to the last real page inside load_users/1, which
  # is the only place that knows how many rows there are.
  @impl true
  def handle_event("page_change", %{"page" => page}, socket) do
    socket =
      socket
      |> assign(:current_page, Pagination.parse_page(page))
      |> load_users()

    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_filters", _params, socket) do
    new_collapsed = !socket.assigns.filters_collapsed
    send(self(), {:update_user_filters_collapsed, new_collapsed})
    {:noreply, assign(socket, :filters_collapsed, new_collapsed)}
  end

  @impl true
  def handle_event("sort_users", %{"field" => field, "direction" => direction}, socket) do
    send(self(), {:update_user_sort, field, direction})
    {:noreply, socket}
  end

  @impl true
  def handle_event("show_create_user_modal", _params, socket) do
    {:noreply, open_create_user_modal(socket)}
  end

  @impl true
  def handle_event("hide_create_user_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_user_modal, false)
      |> assign(:user_form, %{
        "email" => "",
        "name" => "",
        "password" => "",
        "password_confirmation" => ""
      })
      |> assign(:user_error, nil)

    {:noreply, socket}
  end

  @impl true
  def handle_event("create_user", %{"user" => user_params}, socket) do
    current_user = socket.assigns.current_user

    args = %{
      email: user_params["email"],
      password: user_params["password"],
      password_confirmation: user_params["password_confirmation"]
    }

    result =
      User
      |> Ash.Changeset.for_create(:register_with_password, args)
      |> Ash.create(actor: current_user)

    case result do
      {:ok, created_user} ->
        maybe_update_user_name(created_user, user_params["name"], current_user)
        handle_user_created_success(socket)

      {:error, %Ash.Error.Forbidden{} = error} ->
        Logger.warning(
          "Unauthorized user creation attempt by #{current_user.id}: #{inspect(error)}"
        )

        {:noreply, notify_error(socket, "You don't have permission to create users")}

      {:error, error} ->
        Logger.error("Failed to create user: #{inspect(error)}")
        error_message = format_user_creation_error(error)
        {:noreply, assign(socket, :user_error, error_message)}
    end
  end

  # Private helpers

  defp do_search_users(query, socket) do
    # Notify parent to update URL
    send(self(), {:update_user_search, query})

    socket =
      socket
      |> assign(:user_search, query)
      |> assign(:current_page, 1)
      |> load_users()

    {:noreply, socket}
  end

  defp load_users(socket) do
    sort_field = socket.assigns.user_sort_field
    sort_direction = socket.assigns.user_sort_direction
    per_page = socket.assigns.per_page
    current_user = socket.assigns.current_user

    base_query =
      User
      |> Ash.Query.new()
      |> maybe_filter_users(socket.assigns.user_search)

    # Get total count first
    total_count =
      case Ash.count(base_query, actor: current_user) do
        {:ok, count} ->
          count

        {:error, %Ash.Error.Forbidden{}} ->
          0

        {:error, error} ->
          Logger.warning("Failed to count users: #{inspect(error)}")
          0
      end

    # Clamp before reading: a page number left over from before a delete would
    # otherwise offset past the end and render an empty table.
    total_pages = Pagination.total_pages(total_count, per_page)
    page = socket.assigns.current_page |> Pagination.parse_page() |> min(total_pages)

    # Then get paginated results with only needed fields
    query =
      base_query
      |> Ash.Query.select([
        :id,
        :email,
        :name,
        :disabled,
        :is_super_admin,
        :confirmed_at,
        :inserted_at,
        :last_signed_in_at
      ])
      # The id tiebreaker makes the order total: rows created in the same
      # instant tie on inserted_at, and without it Postgres may hand a tied
      # row to two pages and skip another.
      |> Ash.Query.sort([{sort_field, sort_direction}, {:id, :asc}])
      |> Ash.Query.offset(Pagination.offset(page, per_page))
      |> Ash.Query.limit(per_page)

    users =
      case Ash.read(query, actor: current_user) do
        {:ok, users} ->
          # Batch query for tenant membership counts - avoids loading full relationship
          user_ids = Enum.map(users, & &1.id)
          tenant_counts = get_tenant_counts_for_users(user_ids, current_user)

          Enum.map(users, fn user ->
            count = Map.get(tenant_counts, user.id, 0)
            # Add virtual tenant_memberships list for template compatibility
            Map.put(user, :tenant_memberships, List.duplicate(nil, count))
          end)

        {:error, %Ash.Error.Forbidden{}} ->
          Logger.warning("Unauthorized attempt to list users by #{current_user.id}")
          []

        {:error, error} ->
          Logger.error("Failed to load users: #{inspect(error)}")
          []
      end

    displayed_count = length(users)

    socket
    |> stream(:users, users, reset: true)
    |> assign(:current_page, page)
    |> assign(:displayed_count, displayed_count)
    |> assign(:total_count, total_count)
    |> assign(:total_pages, total_pages)
  end

  # Batch query for tenant membership counts - avoids N+1 and loading full relationships
  defp get_tenant_counts_for_users([], _actor), do: %{}

  defp get_tenant_counts_for_users(user_ids, actor) do
    alias ReactiveProxy.Accounts.UserTenantMembership

    query =
      UserTenantMembership
      |> Ash.Query.filter(user_id in ^user_ids)
      |> Ash.Query.select([:user_id])

    case Ash.read(query, actor: actor) do
      {:ok, memberships} ->
        Enum.reduce(memberships, %{}, fn m, acc ->
          Map.update(acc, m.user_id, 1, &(&1 + 1))
        end)

      {:error, error} ->
        Logger.error("Failed to count tenant memberships: #{inspect(error)}")
        %{}
    end
  end

  defp maybe_filter_users(query, ""), do: query

  defp maybe_filter_users(query, search) do
    search_pattern = "%#{search}%"
    Ash.Query.filter(query, ilike(email, ^search_pattern) or ilike(name, ^search_pattern))
  end

  defp maybe_update_user_name(user, name, actor) when is_binary(name) and name != "" do
    case Ash.update(user, %{name: name}, actor: actor) do
      {:ok, user} ->
        {:ok, user}

      {:error, error} ->
        Logger.error("Failed to update user name: #{inspect(error)}")
        {:error, error}
    end
  end

  defp maybe_update_user_name(user, _name, _actor), do: {:ok, user}

  defp handle_user_created_success(socket) do
    socket =
      socket
      |> assign(:show_add_user_modal, false)
      |> assign(:user_form, %{
        "email" => "",
        "name" => "",
        "password" => "",
        "password_confirmation" => ""
      })
      |> assign(:user_error, nil)
      |> notify_success("User created successfully")
      |> load_users()

    {:noreply, socket}
  end

  defp format_user_creation_error(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, ", ", &format_single_user_error/1)
  end

  defp format_user_creation_error(_error), do: "Failed to create user"

  defp format_single_user_error(%Ash.Error.Changes.InvalidAttribute{message: msg}), do: msg
  defp format_single_user_error(%Ash.Error.Changes.InvalidArgument{message: msg}), do: msg

  defp format_single_user_error(%AshAuthentication.Errors.AuthenticationFailed{}),
    do: "Authentication setup failed"

  defp format_single_user_error(error), do: Exception.message(error)
end
