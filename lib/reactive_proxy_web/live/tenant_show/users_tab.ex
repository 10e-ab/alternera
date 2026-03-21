defmodule ReactiveProxyWeb.TenantShow.UsersTab do
  @moduledoc """
  LiveComponent for managing organization users/members in tenant settings.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.{User, UserTenantMembership}

  @per_page 10

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:all_members, [])
      |> assign(:members, [])
      |> assign(:members_page, 1)
      |> assign(:members_total_pages, 1)
      |> assign(:members_total_count, 0)
      |> assign(:editing_member_id, nil)
      |> assign(:editing_member_role, nil)
      |> assign(:show_add_member_modal, false)
      |> assign(:add_member_form, %{"email" => "", "role" => "log_viewer"})
      |> assign(:add_member_error, nil)

    {:ok, socket}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = assigns, socket) do
    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")

    # Load members if not already loaded or if tenant changed
    socket =
      if socket.assigns[:all_members] == [] ||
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
    if ReactiveProxy.Licensing.feature_enabled?(:multi_tenant) do
      current_user = socket.assigns.current_user
      tenant = socket.assigns.tenant

      # Handle both nested and flat param structures
      form_params = params["add_member_form"] || params
      email = form_params["email"]
      role = String.to_existing_atom(form_params["role"])

      case find_or_create_user(email, current_user) do
        {:ok, user} ->
          if member_exists?(tenant.id, user.id, current_user) do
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
    else
      notify_parent({:error, "This feature requires a PRO license"})
      {:noreply, socket}
    end
  end

  def handle_event("members_page", %{"page" => page}, socket) do
    page = page |> String.to_integer() |> max(1) |> min(socket.assigns.members_total_pages)
    {:noreply, paginate_members(socket, page)}
  end

  def handle_event("edit_member_role", %{"member-id" => member_id}, socket) do
    case get_membership(member_id, socket.assigns.current_user) do
      {:ok, member} ->
        socket =
          socket
          |> assign(:editing_member_id, member_id)
          |> assign(:editing_member_role, to_string(member.role))

        {:noreply, socket}

      _ ->
        notify_parent({:error, "Member not found"})
        {:noreply, socket}
    end
  end

  def handle_event("cancel_edit_role", _params, socket) do
    socket =
      socket
      |> assign(:editing_member_id, nil)
      |> assign(:editing_member_role, nil)

    {:noreply, socket}
  end

  def handle_event("update_member_role", %{"member-id" => member_id, "role" => role}, socket) do
    if ReactiveProxy.Licensing.feature_enabled?(:multi_tenant) do
      current_user = socket.assigns.current_user

      case get_membership(member_id, current_user) do
        {:ok, membership} ->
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

        _ ->
          notify_parent({:error, "Member not found"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "This feature requires a PRO license"})
      {:noreply, socket}
    end
  end

  def handle_event("delete_member", %{"member-id" => member_id}, socket) do
    if ReactiveProxy.Licensing.feature_enabled?(:multi_tenant) do
      current_user = socket.assigns.current_user

      case get_membership(member_id, current_user) do
        {:ok, membership} ->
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

        _ ->
          notify_parent({:error, "Member not found"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "This feature requires a PRO license"})
      {:noreply, socket}
    end
  end

  def handle_event("resend_invitation", %{"user-id" => user_id}, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    case get_membership_by_user(tenant.id, user_id, current_user) do
      {:ok, membership} when not is_nil(membership.user) ->
        resend_user_invitation(membership.user, current_user)
        notify_parent({:info, "Invitation email has been resent to #{membership.user.email}"})
        {:noreply, socket}

      _ ->
        notify_parent({:error, "User not found"})
        {:noreply, socket}
    end
  end

  def handle_event("toggle_member_status", %{"member-id" => member_id}, socket) do
    if ReactiveProxy.Licensing.feature_enabled?(:multi_tenant) do
      current_user = socket.assigns.current_user

      case get_membership(member_id, current_user) do
        {:ok, membership} ->
          toggle_membership_status(membership, member_id, current_user, socket)

        _ ->
          notify_parent({:error, "Member not found"})
          {:noreply, socket}
      end
    else
      notify_parent({:error, "This feature requires a PRO license"})
      {:noreply, socket}
    end
  end

  # Private helpers

  defp toggle_membership_status(membership, member_id, current_user, socket) do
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

  defp notify_parent(msg) do
    send(self(), {:users_tab_notify, msg})
  end

  defp load_members(socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    # The membership query is authorized by the actor (scoped to tenant).
    # The nested user load skips authorization because:
    # 1. The membership filter already guarantees we only load users in this tenant
    # 2. The User read policy requires super_admin bypass or self-read, which is too
    #    restrictive for listing tenant members (tenant admins need to see all members)
    # 3. Access to this tab is gated at the LiveView level (tenant admin or super admin)
    #
    # NOTE: The select/2 on the nested user load limits exposed fields, reducing the
    # blast radius. Do NOT add sensitive fields to that select list.
    # The explicit tenant_id filter below is the safety net — even if this component
    # is reused in another context, only this tenant's members are returned.
    #
    # TODO: Re-evaluate when SharesTenantWithActor is fixed to work in a
    # LiveView-mounted context (the policy generates a filter requiring a DB query
    # that Ash can't resolve during a non-Ecto-backed auth pass). Until then, the
    # read is done without authorization; access is guarded at mount time
    # (tenant_admin or PRO super admin).
    query =
      UserTenantMembership
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.select([:id, :user_id, :role, :joined_at, :disabled])
      |> Ash.Query.load(
        user: Ash.Query.select(User, [:id, :email, :is_super_admin, :confirmed_at])
      )

    members =
      case Ash.read(query, actor: current_user, authorize?: false) do
        {:ok, results} ->
          Enum.map(results, fn member ->
            Map.put_new(member, :disabled, false)
          end)

        {:error, error} ->
          Logger.error("Failed to load members for tenant #{tenant.id}: #{inspect(error)}")
          []
      end

    socket
    |> assign(:all_members, members)
    |> paginate_members(socket.assigns.members_page)
  end

  defp paginate_members(socket, page) do
    all = socket.assigns.all_members
    total = length(all)
    total_pages = if total > 0, do: ceil(total / @per_page), else: 1
    page = min(page, total_pages)
    page_items = all |> Enum.drop((page - 1) * @per_page) |> Enum.take(@per_page)

    socket
    |> assign(:members, page_items)
    |> assign(:members_page, page)
    |> assign(:members_total_pages, total_pages)
    |> assign(:members_total_count, total)
  end

  defp get_membership(member_id, current_user) do
    case Ash.get(UserTenantMembership, member_id, load: [:user], actor: current_user) do
      {:ok, membership} -> {:ok, Map.put_new(membership, :disabled, false)}
      error -> error
    end
  end

  defp get_membership_by_user(tenant_id, user_id, current_user) do
    query =
      UserTenantMembership
      |> Ash.Query.filter(tenant_id == ^tenant_id and user_id == ^user_id)
      |> Ash.Query.load([:user])
      |> Ash.Query.limit(1)

    case Ash.read(query, actor: current_user) do
      {:ok, [membership | _]} -> {:ok, Map.put_new(membership, :disabled, false)}
      _ -> {:error, :not_found}
    end
  end

  defp member_exists?(tenant_id, user_id, current_user) do
    query =
      UserTenantMembership
      |> Ash.Query.filter(tenant_id == ^tenant_id and user_id == ^user_id)
      |> Ash.Query.limit(1)

    case Ash.read(query, actor: current_user) do
      {:ok, [_ | _]} -> true
      _ -> false
    end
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

  defp find_or_create_user(email, current_user) do
    # Try to find existing user by email using proper Ash query
    query =
      User
      |> Ash.Query.filter(email == ^email)
      |> Ash.Query.limit(1)

    case Ash.read(query, actor: current_user) do
      {:ok, []} ->
        # User doesn't exist, create an invitation
        # Generate a random temporary password for the user
        temp_password = :crypto.strong_rand_bytes(32) |> Base.encode64()

        case Ash.Changeset.for_create(User, :register_with_password, %{
               email: email,
               password: temp_password,
               password_confirmation: temp_password
             })
             |> Ash.create(actor: current_user) do
          {:ok, user} ->
            # Send password setup email instead of relying on confirmation email
            # This lets the user set their own password and auto-confirms their email
            send_invite_email(user, current_user)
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

  defp resend_user_invitation(user, current_user) do
    # Use password reset flow for resending invites
    # This lets the user set their password and auto-confirms their email
    send_invite_email(user, current_user)
  end

  # Send an invite email using password reset token
  # This allows the user to set their own password and auto-confirms their email
  defp send_invite_email(user, current_user) do
    # Use the request_password_reset_token action to generate and send the email
    # This action looks up user by email and sends the password reset email
    input =
      User
      |> Ash.ActionInput.for_action(:request_password_reset_token, %{email: user.email})

    case Ash.run_action(input, actor: current_user) do
      :ok ->
        Logger.info("Sent invite/password setup email to #{user.email}")
        :ok

      {:error, error} ->
        Logger.error("Failed to send invite email to #{user.email}: #{inspect(error)}")
        :error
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
    Enum.map_join(errors, ", ", fn
      %{field: field, message: message} ->
        "#{field}: #{message}"

      %{message: message} ->
        message

      error ->
        inspect(error)
    end)
  end

  defp format_changeset_errors(error), do: inspect(error)

  defp format_role(:tenant_admin), do: "Administrator"
  defp format_role(:test_admin), do: "Test Admin"
  defp format_role(:log_viewer), do: "Log Viewer"
  defp format_role(role), do: Phoenix.Naming.humanize(to_string(role))
end
