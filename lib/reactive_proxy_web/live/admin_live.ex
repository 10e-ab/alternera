defmodule ReactiveProxyWeb.AdminLive do
  @moduledoc """
  Admin section for super administrators to manage users and tenants.
  """

  use ReactiveProxyWeb, :live_view
  import ReactiveProxyWeb.NotificationHelpers
  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.{User, Tenant, UserTenantMembership}

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(params, _session, socket) do
    current_user = socket.assigns.current_user

    if current_user.is_super_admin do
      # Build current_uri from params to preserve query params from other pages
      current_uri = build_admin_uri(params)

      # Read active tab from URL params, default to "users"
      active_tab = Map.get(params, "admin_tab", "users")

      # Read filter params from URL
      user_search = Map.get(params, "user", "")
      tenant_search = Map.get(params, "tenant", "")

      socket =
        socket
        |> assign(:page_title, "Admin")
        |> assign(:active_tab, active_tab)
        |> assign(:current_scope, :admin)
        |> assign(:current_uri, current_uri)
        |> assign(:query_string, get_query_string(current_uri))
        |> assign(:show_add_user_modal, false)
        |> assign(:show_add_tenant_modal, false)
        |> assign(:editing_tenant, nil)
        |> assign(:user_search, user_search)
        |> assign(:tenant_search, tenant_search)
        |> assign(:tenant_form, %{"name" => ""})
        |> assign(:tenant_error, nil)
        |> assign(:user_form, %{
          "email" => "",
          "name" => "",
          "password" => "",
          "password_confirmation" => ""
        })
        |> assign(:user_error, nil)
        |> load_users()
        |> load_tenants()

      {:ok, socket}
    else
      socket =
        socket
        |> notify_error("You must be a super admin to access this page")
        |> redirect(to: ~p"/")

      {:ok, socket}
    end
  end

  @impl true
  def handle_params(%{"admin_tab" => tab} = params, _uri, socket)
      when tab in ["users", "tenants"] do
    # Update current_uri to preserve query params
    current_uri = build_admin_uri(params)
    query_string = get_query_string(current_uri)

    # Read filter params from URL if present
    user_search = Map.get(params, "user", socket.assigns.user_search)
    tenant_search = Map.get(params, "tenant", socket.assigns.tenant_search)

    {:noreply,
     socket
     |> assign(:active_tab, tab)
     |> assign(:current_uri, current_uri)
     |> assign(:query_string, query_string)
     |> assign(:user_search, user_search)
     |> assign(:tenant_search, tenant_search)}
  end

  def handle_params(params, _uri, socket) do
    # Update current_uri to preserve query params
    current_uri = build_admin_uri(params)
    query_string = get_query_string(current_uri)

    # Read filter params from URL if present
    user_search = Map.get(params, "user", socket.assigns.user_search)
    tenant_search = Map.get(params, "tenant", socket.assigns.tenant_search)

    {:noreply,
     socket
     |> assign(:current_uri, current_uri)
     |> assign(:query_string, query_string)
     |> assign(:user_search, user_search)
     |> assign(:tenant_search, tenant_search)}
  end

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    # Get current URI and update just the admin_tab parameter
    uri = URI.parse(socket.assigns[:current_uri] || "/admin")

    # Parse existing query params
    existing_params =
      case uri.query do
        nil -> %{}
        query -> URI.decode_query(query)
      end

    # Update admin_tab param
    updated_params = Map.put(existing_params, "admin_tab", tab)

    # Build new URI
    new_uri =
      if map_size(updated_params) > 0 do
        "/admin?" <> URI.encode_query(updated_params)
      else
        "/admin?admin_tab=#{tab}"
      end

    {:noreply,
     socket
     |> assign(:active_tab, tab)
     |> push_patch(to: new_uri)}
  end

  def handle_event("search_users", %{"value" => query}, socket) do
    # Parse current URI to get existing query params
    uri = URI.parse(socket.assigns[:current_uri] || "/admin")

    existing_params =
      case uri.query do
        nil -> %{}
        query_str -> URI.decode_query(query_str)
      end

    # Update or remove user parameter
    updated_params =
      if query == "" do
        Map.delete(existing_params, "user")
      else
        Map.put(existing_params, "user", query)
      end

    # Build new URI
    new_uri =
      if map_size(updated_params) > 0 do
        "/admin?" <> URI.encode_query(updated_params)
      else
        "/admin"
      end

    socket =
      socket
      |> assign(:user_search, query)
      |> load_users()

    {:noreply, push_patch(socket, to: new_uri)}
  end

  def handle_event("search_tenants", %{"value" => query}, socket) do
    # Parse current URI to get existing query params
    uri = URI.parse(socket.assigns[:current_uri] || "/admin")

    existing_params =
      case uri.query do
        nil -> %{}
        query_str -> URI.decode_query(query_str)
      end

    # Update or remove tenant parameter
    updated_params =
      if query == "" do
        Map.delete(existing_params, "tenant")
      else
        Map.put(existing_params, "tenant", query)
      end

    # Build new URI
    new_uri =
      if map_size(updated_params) > 0 do
        "/admin?" <> URI.encode_query(updated_params)
      else
        "/admin"
      end

    socket =
      socket
      |> assign(:tenant_search, query)
      |> load_tenants()

    {:noreply, push_patch(socket, to: new_uri)}
  end

  def handle_event("show_create_tenant_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_tenant_modal, true)
      |> assign(:tenant_form, %{"name" => ""})
      |> assign(:tenant_error, nil)

    {:noreply, socket}
  end

  def handle_event("hide_create_tenant_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_tenant_modal, false)
      |> assign(:tenant_form, %{"name" => ""})
      |> assign(:tenant_error, nil)

    {:noreply, socket}
  end

  def handle_event("create_tenant", %{"tenant" => tenant_params}, socket) do
    current_user = socket.assigns.current_user

    # Only super admins can create tenants
    if current_user.is_super_admin do
      # Use Ash.Changeset.for_create for proper handling
      result =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: tenant_params["name"]})
        |> Ash.create(authorize?: false)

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

        {:error, error} ->
          Logger.error("Failed to create tenant: #{inspect(error)}")

          error_message =
            case error do
              %Ash.Error.Invalid{errors: errors} ->
                errors
                |> Enum.map_join(", ", fn
                  %Ash.Error.Changes.InvalidAttribute{message: msg} -> msg
                  %Ash.Error.Changes.Required{field: field} -> "#{field} is required"
                  error -> Exception.message(error)
                end)

              _ ->
                "Failed to create tenant"
            end

          socket =
            socket
            |> assign(:tenant_error, error_message)

          {:noreply, socket}
      end
    else
      {:noreply, notify_error(socket, "You must be a super admin to create tenants")}
    end
  end

  def handle_event("show_create_user_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_user_modal, true)
      |> assign(:user_form, %{
        "email" => "",
        "name" => "",
        "password" => "",
        "password_confirmation" => ""
      })
      |> assign(:user_error, nil)

    {:noreply, socket}
  end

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

  def handle_event("create_user", %{"user" => user_params}, socket) do
    current_user = socket.assigns.current_user

    # Only super admins can create users
    if current_user.is_super_admin do
      # The register_with_password action expects arguments, not attributes
      args = %{
        email: user_params["email"],
        password: user_params["password"],
        password_confirmation: user_params["password_confirmation"]
      }

      # First create the user with the register_with_password action
      result =
        User
        |> Ash.Changeset.for_create(:register_with_password, args)
        |> Ash.create(authorize?: false)

      case result do
        {:ok, created_user} ->
          # If name was provided, update it separately
          _final_user =
            if user_params["name"] && user_params["name"] != "" do
              case Ash.update(created_user, %{name: user_params["name"]}, authorize?: false) do
                {:ok, updated} -> updated
                _ -> created_user
              end
            else
              created_user
            end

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

        {:error, error} ->
          error_message =
            case error do
              %Ash.Error.Invalid{errors: errors} ->
                errors
                |> Enum.map_join(", ", fn
                  %Ash.Error.Changes.InvalidAttribute{message: msg} ->
                    msg

                  %Ash.Error.Changes.InvalidArgument{message: msg} ->
                    msg

                  %AshAuthentication.Errors.AuthenticationFailed{} ->
                    "Authentication setup failed"

                  error ->
                    Exception.message(error)
                end)

              _ ->
                "Failed to create user"
            end

          socket =
            socket
            |> assign(:user_error, error_message)

          {:noreply, socket}
      end
    else
      {:noreply, notify_error(socket, "You must be a super admin to create users")}
    end
  end

  # Private functions

  defp load_users(socket) do
    query =
      User
      |> Ash.Query.new()
      |> maybe_filter_users(socket.assigns.user_search)
      |> Ash.Query.load([:tenant_memberships])
      |> Ash.Query.sort(id: :desc)

    users =
      case Ash.read(query, actor: socket.assigns.current_user, authorize?: false) do
        {:ok, users} ->
          users

        {:error, error} ->
          require Logger
          Logger.error("Failed to load users: #{inspect(error)}")
          []
      end

    assign(socket, :users, users)
  end

  defp load_tenants(socket) do
    query =
      Tenant
      |> Ash.Query.new()
      |> maybe_filter_tenants(socket.assigns.tenant_search)
      |> Ash.Query.sort(id: :desc)

    tenants =
      case Ash.read(query, actor: socket.assigns.current_user, authorize?: false) do
        {:ok, tenants} ->
          # Load member counts for each tenant
          Enum.map(tenants, fn tenant ->
            member_count =
              case UserTenantMembership
                   |> Ash.Query.filter(tenant_id == ^tenant.id)
                   |> Ash.count(authorize?: false) do
                {:ok, count} ->
                  count

                {:error, error} ->
                  require Logger

                  Logger.error(
                    "Failed to count members for tenant #{tenant.id}: #{inspect(error)}"
                  )

                  0
              end

            Map.put(tenant, :member_count, member_count)
          end)

        {:error, error} ->
          require Logger
          Logger.error("Failed to load tenants: #{inspect(error)}")
          []
      end

    assign(socket, :tenants, tenants)
  end

  defp maybe_filter_users(query, "") do
    query
  end

  defp maybe_filter_users(query, search) do
    search_pattern = "%#{search}%"

    Ash.Query.filter(
      query,
      ilike(email, ^search_pattern) or ilike(name, ^search_pattern)
    )
  end

  defp maybe_filter_tenants(query, "") do
    query
  end

  defp maybe_filter_tenants(query, search) do
    search_pattern = "%#{search}%"
    Ash.Query.filter(query, ilike(name, ^search_pattern))
  end

  # Build current URI to preserve query params from other pages
  defp build_admin_uri(params) do
    # Keep ALL params including "tab" - other pages like monitor also use "tab"
    # Admin only uses tab when it's "users" or "tenants", otherwise it's preserved for other pages
    query_params =
      params
      |> Enum.filter(fn
        {_key, list} when is_list(list) -> length(list) > 0
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.into(%{})

    if map_size(query_params) > 0 do
      "/admin?" <> URI.encode_query(query_params)
    else
      "/admin"
    end
  end

  # Helper function to extract query string from current_uri for use in navigation links
  defp get_query_string(current_uri) when is_binary(current_uri) do
    uri = URI.parse(current_uri)
    if uri.query, do: "?" <> uri.query, else: ""
  end

  defp get_query_string(_), do: ""
end
