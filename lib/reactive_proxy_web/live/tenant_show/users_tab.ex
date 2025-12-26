defmodule ReactiveProxyWeb.TenantShow.UsersTab do
  @moduledoc """
  LiveComponent for managing organization users/members in tenant settings.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.{User, UserTenantMembership}

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:members, [])
      |> assign(:editing_member_id, nil)
      |> assign(:editing_member_role, nil)
      |> assign(:show_add_member_modal, false)
      |> assign(:add_member_form, %{"email" => "", "role" => "log_viewer"})
      |> assign(:add_member_error, nil)

    {:ok, socket}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = _assigns, socket) do
    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)

    # Load members if not already loaded or if tenant changed
    socket =
      if socket.assigns[:members] == [] ||
           Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> load_members()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("show_add_member_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_member_modal, true)
      |> assign(:add_member_form, %{"email" => "", "role" => "log_viewer"})
      |> assign(:add_member_error, nil)

    {:noreply, socket}
  end

  def handle_event("hide_add_member_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_member_modal, false)
      |> assign(:add_member_error, nil)

    {:noreply, socket}
  end

  def handle_event("update_add_member_form", %{"add_member_form" => form_params}, socket) do
    socket = assign(socket, :add_member_form, form_params)
    {:noreply, socket}
  end

  def handle_event("add_member", params, socket) do
    current_user = socket.assigns.current_user
    tenant = socket.assigns.tenant

    # Handle both nested and flat param structures
    form_params = params["add_member_form"] || params
    email = form_params["email"]
    role = String.to_existing_atom(form_params["role"])

    case find_or_create_user(email) do
      {:ok, user} ->
        if member_exists?(socket.assigns.members, user, email) do
          socket =
            socket
            |> assign(:add_member_error, "User is already a member of this organization")
            |> assign(:show_add_member_modal, true)

          {:noreply, socket}
        else
          create_tenant_membership(user, tenant, role, current_user, socket)
        end

      {:error, reason} ->
        Logger.error("Failed to find or create user for email #{email}: #{inspect(reason)}")
        socket = assign(socket, :add_member_error, reason)
        {:noreply, socket}
    end
  end

  def handle_event("edit_member_role", %{"member-id" => member_id}, socket) do
    member = Enum.find(socket.assigns.members, &(&1.id == member_id))

    socket =
      socket
      |> assign(:editing_member_id, member_id)
      |> assign(:editing_member_role, to_string(member.role))

    {:noreply, socket}
  end

  def handle_event("cancel_edit_role", _params, socket) do
    socket =
      socket
      |> assign(:editing_member_id, nil)
      |> assign(:editing_member_role, nil)

    {:noreply, socket}
  end

  def handle_event("update_member_role", %{"member-id" => member_id, "role" => role}, socket) do
    current_user = socket.assigns.current_user

    membership = Enum.find(socket.assigns.members, &(&1.id == member_id))

    case UserTenantMembership.update(membership, %{role: String.to_existing_atom(role)},
           actor: current_user
         ) do
      {:ok, _updated_membership} ->
        socket =
          socket
          |> assign(:editing_member_id, nil)
          |> assign(:editing_member_role, nil)
          |> load_members()

        notify_parent({:success, "Role updated successfully"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update member role for #{member_id}: #{inspect(error)}")
        notify_parent({:error, "Failed to update role"})
        {:noreply, socket}
    end
  end

  def handle_event("delete_member", %{"member-id" => member_id}, socket) do
    current_user = socket.assigns.current_user

    membership = Enum.find(socket.assigns.members, &(&1.id == member_id))

    # Don't allow deleting yourself
    if membership.user_id == current_user.id do
      notify_parent({:error, "You cannot remove yourself from the organization"})
      {:noreply, socket}
    else
      case UserTenantMembership.destroy(membership, actor: current_user) do
        :ok ->
          socket = load_members(socket)
          notify_parent({:success, "Member removed successfully"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete member #{member_id}: #{inspect(error)}")
          notify_parent({:error, "Failed to remove member"})
          {:noreply, socket}
      end
    end
  end

  def handle_event("resend_invitation", %{"user-id" => user_id}, socket) do
    # Find the user who needs invitation resent
    membership = Enum.find(socket.assigns.members, &(&1.user_id == user_id))

    if membership && membership.user do
      resend_user_invitation(membership.user)
      notify_parent({:info, "Invitation email has been resent to #{membership.user.email}"})
      {:noreply, socket}
    else
      notify_parent({:error, "User not found"})
      {:noreply, socket}
    end
  end

  def handle_event("toggle_member_status", %{"member-id" => member_id}, socket) do
    current_user = socket.assigns.current_user

    membership = Enum.find(socket.assigns.members, &(&1.id == member_id))

    # Don't allow disabling yourself
    if membership.user_id == current_user.id do
      notify_parent({:error, "You cannot disable yourself"})
      {:noreply, socket}
    else
      new_status = !membership.disabled

      case UserTenantMembership.update(membership, %{disabled: new_status}, actor: current_user) do
        {:ok, _updated_membership} ->
          status_text = if new_status, do: "disabled", else: "enabled"
          socket = load_members(socket)
          notify_parent({:success, "Member #{status_text} successfully"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to toggle member status for #{member_id}: #{inspect(error)}")
          notify_parent({:error, "Failed to update member status"})
          {:noreply, socket}
      end
    end
  end

  # Private helpers

  defp notify_parent(msg) do
    send(self(), {:users_tab_notify, msg})
  end

  defp load_members(socket) do
    tenant = socket.assigns.tenant

    query =
      UserTenantMembership
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.load([:user])

    members =
      case Ash.read(query, actor: :system, authorize?: false) do
        {:ok, results} ->
          # Ensure disabled field has a value
          Enum.map(results, fn member ->
            Map.put_new(member, :disabled, false)
          end)

        _ ->
          []
      end

    assign(socket, :members, members)
  end

  defp member_exists?(members, user, email) do
    Enum.find(members, fn member ->
      member.user_id == user.id ||
        (member.user && String.downcase(to_string(member.user.email)) == String.downcase(email))
    end)
  end

  defp create_tenant_membership(user, tenant, role, current_user, socket) do
    case UserTenantMembership.create(
           %{user_id: user.id, tenant_id: tenant.id, role: role},
           actor: current_user
         ) do
      {:ok, _membership} ->
        socket =
          socket
          |> assign(:show_add_member_modal, false)
          |> assign(:add_member_error, nil)
          |> load_members()

        notify_parent({:success, "Member added successfully"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to add member to tenant #{tenant.id}: #{inspect(error)}")
        error_message = format_membership_error(error)
        socket = assign(socket, :add_member_error, error_message)
        {:noreply, socket}
    end
  end

  defp find_or_create_user(email) do
    # Try to find existing user by email using proper Ash query
    query =
      User
      |> Ash.Query.filter(email == ^email)
      |> Ash.Query.limit(1)

    case Ash.read(query, authorize?: false) do
      {:ok, []} ->
        # User doesn't exist, create an invitation
        # Generate a random temporary password for the user
        temp_password = :crypto.strong_rand_bytes(32) |> Base.encode64()

        case Ash.Changeset.for_create(User, :register_with_password, %{
               email: email,
               password: temp_password,
               password_confirmation: temp_password
             })
             |> Ash.create(authorize?: false) do
          {:ok, user} ->
            # The user has been created, they will receive a confirmation email
            # due to the confirm_new_user add-on in the User resource
            {:ok, user}

          {:error, %Ash.Changeset{} = changeset} ->
            # Try to extract a meaningful error message
            error = format_changeset_errors(changeset)
            {:error, error}

          {:error, error} ->
            # Handle non-changeset errors
            {:error, "Failed to create user: #{inspect(error)}"}
        end

      {:ok, [user | _]} ->
        # User already exists
        {:ok, user}

      {:error, _error} ->
        {:error, "Failed to lookup user"}
    end
  end

  defp resend_user_invitation(user) do
    # Get the confirmation strategy
    strategy = AshAuthentication.Info.strategy!(User, :confirm_new_user)

    # Create a token manually
    claims = %{
      "act" => to_string(strategy.name),
      "pur" => "confirm",
      "sub" => AshAuthentication.user_to_subject(user)
    }

    # Generate the token using Joken - pass lifetime as tuple
    case AshAuthentication.Jwt.token_for_user(user, claims,
           # This is already a tuple like {3, :days}
           token_lifetime: strategy.token_lifetime,
           purpose: :confirm
         ) do
      {:ok, token, _claims} ->
        # Send the confirmation email
        {sender_module, _opts} = strategy.sender
        sender_module.send(user, token, nil)
        :ok

      _ ->
        # Fallback: just send with a simple token
        token = Base.url_encode64(:crypto.strong_rand_bytes(32))
        {sender_module, _opts} = strategy.sender
        sender_module.send(user, token, nil)
        :ok
    end
  end

  defp format_membership_error(error) do
    cond do
      String.contains?(inspect(error), "user_tenant_memberships_user_id_tenant_id_index") ->
        "User is already a member of this organization"

      String.contains?(inspect(error), "unique_constraint") ->
        "This user is already a member"

      true ->
        format_changeset_errors(error)
    end
  end

  defp format_changeset_errors(%Ash.Changeset{errors: errors}) do
    errors
    |> Enum.map(fn
      %{field: field, message: message} ->
        "#{field}: #{message}"

      %{message: message} ->
        message

      error ->
        inspect(error)
    end)
    |> Enum.join(", ")
  end

  defp format_changeset_errors(error), do: inspect(error)

  defp format_role(:tenant_admin), do: "Administrator"
  defp format_role(:test_admin), do: "Test Admin"
  defp format_role(:log_viewer), do: "Log Viewer"
  defp format_role(:proxy_user), do: "Proxy User"
  defp format_role(role), do: Phoenix.Naming.humanize(to_string(role))
end
