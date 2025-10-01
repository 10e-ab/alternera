defmodule ReactiveProxyWeb.UsersLive do
  @moduledoc """
  LiveView for managing users and their roles within a tenant.
  Only accessible by tenant admins.
  """

  use ReactiveProxyWeb, :live_view
  import ReactiveProxyWeb.NotificationHelpers
  require Logger
  alias ReactiveProxy.Accounts.{User, UserTenantMembership}

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant

    # Check if user is a tenant admin
    if is_tenant_admin?(current_user, current_tenant) do
      socket =
        socket
        |> assign(:page_title, "User Management")
        |> assign(:current_scope, current_tenant)
        |> assign(:current_uri, "/users")
        |> assign(:show_add_modal, false)
        |> assign(:add_email, "")
        |> assign(:add_role, "log_viewer")
        |> assign(:add_error, nil)
        |> assign(:editing_membership, nil)
        |> assign(:editing_user, nil)
        |> assign(:edit_form, %{})
        |> load_memberships()

      {:ok, socket}
    else
      socket =
        socket
        |> notify_error("You must be a tenant admin to access this page")
        |> redirect(to: ~p"/")

      {:ok, socket}
    end
  end

  @impl true
  def handle_event("show_add_modal", _params, socket) do
    Logger.info("[Users] Showing add user modal")

    socket =
      socket
      |> assign(:show_add_modal, true)
      |> assign(:add_email, "")
      |> assign(:add_role, "log_viewer")
      |> assign(:add_error, nil)

    {:noreply, socket}
  end

  def handle_event("hide_add_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_modal, false)
      |> assign(:add_error, nil)

    {:noreply, socket}
  end

  def handle_event("update_add_form", %{"email" => email, "role" => role}, socket) do
    socket =
      socket
      |> assign(:add_email, email)
      |> assign(:add_role, role)
      |> assign(:add_error, nil)

    {:noreply, socket}
  end

  def handle_event("add_user", %{"email" => email, "role" => role}, socket) do
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    # Find user by email
    case find_user_by_email(email) do
      {:ok, user} ->
        # Check if user is already a member
        case UserTenantMembership.by_user_and_tenant(
               %{
                 user_id: user.id,
                 tenant_id: tenant_id
               },
               actor: current_user
             ) do
          {:ok, [_existing | _]} ->
            socket =
              socket
              |> assign(:add_error, "User is already a member of this tenant")

            {:noreply, socket}

          _ ->
            # Add user to tenant
            role_atom = String.to_existing_atom(role)

            case UserTenantMembership.create(
                   %{
                     user_id: user.id,
                     tenant_id: tenant_id,
                     role: role_atom
                   },
                   actor: current_user
                 ) do
              {:ok, _membership} ->
                socket =
                  socket
                  |> assign(:show_add_modal, false)
                  |> assign(:add_error, nil)
                  |> notify_success("User added successfully")
                  |> load_memberships()

                {:noreply, socket}

              {:error, error} ->
                Logger.error(
                  "Failed to add user #{user.id} to tenant #{tenant_id}: #{inspect(error)}"
                )

                socket =
                  socket
                  |> assign(:add_error, "Failed to add user to tenant")

                {:noreply, socket}
            end
        end

      {:error, :not_found} ->
        socket =
          socket
          |> assign(
            :add_error,
            "No user found with that email address. The user must have an account before being added to this tenant."
          )

        {:noreply, socket}
    end
  end

  def handle_event("edit_user", %{"user-id" => user_id}, socket) do
    # Find the user
    case find_user_by_id(user_id) do
      {:ok, user} ->
        socket =
          socket
          |> assign(:editing_user, user_id)
          |> assign(:edit_form, %{
            "name" => user.name || "",
            "email" => user.email || ""
          })

        {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("cancel_edit_user", _params, socket) do
    socket =
      socket
      |> assign(:editing_user, nil)
      |> assign(:edit_form, %{})

    {:noreply, socket}
  end

  def handle_event("update_edit_form", %{"edit_form" => form_params}, socket) do
    socket = assign(socket, :edit_form, form_params)
    {:noreply, socket}
  end

  def handle_event("save_user", %{"edit_form" => form_params}, socket) do
    user_id = socket.assigns.editing_user
    current_user = socket.assigns.current_user

    case find_user_by_id(user_id) do
      {:ok, user} ->
        update_params = %{
          name: form_params["name"],
          email: form_params["email"]
        }

        # Use the new update action
        case Ash.update(user, update_params,
               action: :update,
               actor: current_user,
               authorize?: false
             ) do
          {:ok, _updated_user} ->
            socket =
              socket
              |> assign(:editing_user, nil)
              |> assign(:edit_form, %{})
              |> notify_success("User updated successfully")
              |> load_memberships()

            {:noreply, socket}

          {:error, changeset} ->
            error_message =
              case changeset do
                %Ash.Changeset{errors: errors} when errors != [] ->
                  errors
                  |> Enum.map(fn error ->
                    case error do
                      %{field: field, message: message} -> "#{field}: #{message}"
                      %{message: message} -> message
                      _ -> "Unknown error"
                    end
                  end)
                  |> Enum.join(", ")

                _ ->
                  "Failed to update user"
              end

            socket = notify_error(socket, error_message)
            {:noreply, socket}
        end

      _ ->
        socket = notify_error(socket, "User not found")
        {:noreply, socket}
    end
  end

  def handle_event("edit_role", %{"membership-id" => membership_id}, socket) do
    socket = assign(socket, :editing_membership, membership_id)
    {:noreply, socket}
  end

  def handle_event("cancel_edit", _params, socket) do
    socket = assign(socket, :editing_membership, nil)
    {:noreply, socket}
  end

  def handle_event("update_role", %{"membership-id" => membership_id, "role" => role}, socket) do
    current_user = socket.assigns.current_user

    role_atom = String.to_existing_atom(role)

    case Ash.get(UserTenantMembership, membership_id, actor: current_user) do
      {:ok, membership} ->
        case UserTenantMembership.update(membership, %{role: role_atom}, actor: current_user) do
          {:ok, _updated} ->
            socket =
              socket
              |> assign(:editing_membership, nil)
              |> notify_success("Role updated successfully")
              |> load_memberships()

            {:noreply, socket}

          {:error, _} ->
            socket = notify_error(socket, "Failed to update role")
            {:noreply, socket}
        end

      {:error, _} ->
        socket = notify_error(socket, "Membership not found")
        {:noreply, socket}
    end
  end

  def handle_event("remove_user", %{"membership-id" => membership_id}, socket) do
    current_user = socket.assigns.current_user

    case Ash.get(UserTenantMembership, membership_id, actor: current_user) do
      {:ok, membership} ->
        # Don't allow removing yourself if you're the last admin
        if membership.user_id == current_user.id && membership.role == :tenant_admin do
          if count_tenant_admins(socket) <= 1 do
            socket = notify_error(socket, "Cannot remove the last tenant admin")
            {:noreply, socket}
          else
            remove_membership(membership, socket)
          end
        else
          remove_membership(membership, socket)
        end

      {:error, _} ->
        socket = notify_error(socket, "Membership not found")
        {:noreply, socket}
    end
  end

  defp remove_membership(membership, socket) do
    current_user = socket.assigns.current_user

    case UserTenantMembership.destroy(membership, actor: current_user) do
      :ok ->
        socket =
          socket
          |> notify_success("User removed from tenant")
          |> load_memberships()

        {:noreply, socket}

      {:error, _} ->
        socket = notify_error(socket, "Failed to remove user")
        {:noreply, socket}
    end
  end

  defp load_memberships(socket) do
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    import Ash.Query

    query =
      UserTenantMembership
      |> filter(tenant_id == ^tenant_id)
      |> sort(joined_at: :desc)

    memberships =
      case Ash.read(query, actor: current_user) do
        {:ok, results} ->
          # Load the user relationship
          case Ash.load(results, [:user], actor: current_user) do
            {:ok, loaded} -> loaded
            _ -> []
          end

        {:error, _} ->
          []
      end

    assign(socket, :memberships, memberships)
  end

  defp is_tenant_admin?(user, tenant) do
    if tenant && user do
      import Ash.Query

      query =
        UserTenantMembership
        |> filter(user_id == ^user.id and tenant_id == ^tenant.id and role == :tenant_admin)

      case Ash.read(query, actor: user) do
        {:ok, [_ | _]} -> true
        _ -> false
      end
    else
      false
    end
  end

  defp find_user_by_email(email) do
    import Ash.Query

    query =
      User
      |> filter(email == ^email)

    case Ash.read(query, actor: :system, authorize?: false) do
      {:ok, [user | _]} -> {:ok, user}
      _ -> {:error, :not_found}
    end
  end

  defp find_user_by_id(user_id) do
    case Ash.get(User, user_id, actor: :system, authorize?: false) do
      {:ok, user} -> {:ok, user}
      _ -> {:error, :not_found}
    end
  end

  defp count_tenant_admins(socket) do
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    import Ash.Query

    query =
      UserTenantMembership
      |> filter(tenant_id == ^tenant_id and role == :tenant_admin)

    case Ash.count(query, actor: socket.assigns.current_user) do
      {:ok, count} -> count
      _ -> 0
    end
  end

  defp role_display(role) do
    case role do
      :tenant_admin -> "Tenant Admin"
      :mock_admin -> "Mock Admin"
      :log_viewer -> "Log Viewer"
      :proxy_user -> "Proxy User"
      _ -> to_string(role)
    end
  end

  defp role_badge_class(role) do
    case role do
      :tenant_admin -> "bg-purple-100 text-purple-800 dark:bg-purple-900/30 dark:text-purple-300"
      :mock_admin -> "bg-blue-100 text-blue-800 dark:bg-blue-900/30 dark:text-blue-300"
      :log_viewer -> "bg-green-100 text-green-800 dark:bg-green-900/30 dark:text-green-300"
      :proxy_user -> "bg-gray-100 text-gray-800 dark:bg-gray-900/30 dark:text-gray-300"
      _ -> "bg-gray-100 text-gray-800 dark:bg-gray-900/30 dark:text-gray-300"
    end
  end
end
