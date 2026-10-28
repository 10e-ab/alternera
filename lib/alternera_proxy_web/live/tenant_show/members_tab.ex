defmodule AlterneraProxyWeb.TenantShow.MembersTab do
  @moduledoc """
  LiveComponent for managing tenant members in the tenant page.

  ## Email disabled

  `@email_enabled` (`AlterneraProxy.SystemSettings.email_enabled?/0`, read once
  at mount) decides what "add member" does with an address that has no
  account. With email on, the account is created with a throw-away password
  and an invitation is mailed. With email off that account could never sign
  in — nobody knows the password and no mail carries a link to set one — so
  it is NOT created: the dialog says a super admin must create it, with a
  password, under Admin → Users first. Existing accounts are added either
  way. The Unverified marker and the resend-invitation control go too, since
  nothing is ever confirmed without mail.

  ## May see masked values

  With the `:masking_access` gate on (`@masking_access`, read when the tab
  updates and again when a dialog or row editor opens), the Add Member dialog
  and the row editor carry the `view_unmasked` checkbox of
  `AlterneraProxyWeb.Components.UnmaskedAccess`, and the list marks a member
  below Administrator who has the flag. An Administrator gets no mark: the
  role says it. With the gate off none of it is rendered.

  The forms send what was submitted and nothing else decides: the
  membership's own validation refuses a grant, and the refusal is shown on
  the checkbox with the form left open.

  ## Chosen assistant users

  While the `:assistant` licensing gate is on and the tenant offers the
  assistant to chosen members only (`AlterneraProxy.Assistant.TenantConfig`
  `users: :chosen`; `@assistant_chosen?`, read when the tab updates), each
  row carries an **Assistant** checkbox over the membership's
  `assistant_allowed`, saved at once through its `:update` action as the
  current user. A tenant admin, and a super admin, always may use it
  (`AlterneraProxy.Assistant.Access`), so their box is ticked and disabled,
  with a title that says why.
  """

  use AlterneraProxyWeb, :live_component

  import AlterneraProxyWeb.Components.UnmaskedAccess,
    only: [view_unmasked_field: 1, view_unmasked_mark: 1]

  require Logger
  require Ash.Query

  alias AlterneraProxy.Accounts.{User, UserTenantMembership}
  alias AlterneraProxy.Assistant.Availability
  alias AlterneraProxy.Assistant.TenantConfig
  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxyWeb.Components.UnmaskedAccess
  alias AlterneraProxyWeb.Live.Shared.Pagination
  alias AlterneraProxyWeb.NotificationHelpers

  @blank_add_member_form %{"email" => "", "role" => "log_viewer", "view_unmasked" => "false"}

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
      |> assign(:editing_member_view_unmasked, false)
      |> assign(:edit_member_errors, [])
      |> assign(:show_add_member_modal, false)
      |> assign(:add_member_form, @blank_add_member_form)
      |> assign(:add_member_error, nil)
      |> assign(:add_member_flag_errors, [])
      |> assign(:masking_access, UnmaskedAccess.gate_on?())
      |> assign(:email_enabled, AlterneraProxy.SystemSettings.email_enabled?())

    {:ok, socket}
  end

  @impl true
  def update(%{tenant: tenant, current_user: current_user} = assigns, socket) do
    socket =
      socket
      |> assign(:tenant, tenant)
      |> assign(:current_user, current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:masking_access, UnmaskedAccess.gate_on?())
      |> assign(:assistant_chosen?, assistant_chosen?(tenant.id))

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
      |> assign(:add_member_form, @blank_add_member_form)
      |> assign(:add_member_error, nil)
      |> assign(:add_member_flag_errors, [])
      |> assign(:masking_access, UnmaskedAccess.gate_on?())

    {:noreply, socket}
  end

  def handle_event("hide_add_member_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_member_modal, false)
      |> assign(:add_member_error, nil)
      |> assign(:add_member_flag_errors, [])

    {:noreply, socket}
  end

  def handle_event("update_add_member_form", %{"add_member_form" => form_params}, socket) do
    socket = assign(socket, :add_member_form, form_params)
    {:noreply, socket}
  end

  # The dialog's own change event. It exists for the checkbox: which role is
  # selected decides whether the box is the member's to tick or implied, so
  # the form state has to follow the select. A disabled checkbox sends
  # nothing, and the state keeps what was ticked before the role implied it.
  def handle_event("add_member_form_change", params, socket) do
    {:noreply, assign(socket, :add_member_form, merge_add_member_form(socket, params))}
  end

  def handle_event("add_member", params, socket) do
    if AlterneraProxy.Licensing.feature_enabled?(:multi_tenant) do
      current_user = socket.assigns.current_user
      tenant = socket.assigns.tenant

      # Handle both nested and flat param structures
      form_params = params["add_member_form"] || params
      email = form_params["email"]
      role = String.to_existing_atom(form_params["role"])
      attrs = UnmaskedAccess.put_submitted(%{role: role}, form_params)

      socket =
        socket
        |> assign(:add_member_form, merge_add_member_form(socket, form_params))
        |> assign(:add_member_flag_errors, [])

      # Read fresh, not from the mount-time assign: email switched off under
      # Admin → System while this tab is open must not create an account
      # whose invitation can never be sent.
      email_enabled = AlterneraProxy.SystemSettings.email_enabled?()

      case find_or_create_user(email, current_user, email_enabled) do
        {:ok, user} ->
          if member_exists?(tenant.id, user.id, current_user) do
            socket =
              socket
              |> assign(:add_member_error, "User is already a member of this tenant")
              |> assign(:show_add_member_modal, true)

            {:noreply, socket}
          else
            create_tenant_membership(user, tenant, attrs, current_user, socket)
          end

        {:error, reason} ->
          Logger.error(
            "Failed to find or create user for email #{inspect(email)}: #{inspect(reason)}"
          )

          socket = assign(socket, :add_member_error, reason)
          {:noreply, socket}
      end
    else
      notify_parent({:error, "This feature requires a PRO license"})
      {:noreply, socket}
    end
  end

  def handle_event("members_page", %{"page" => page}, socket) do
    {:noreply, paginate_members(socket, Pagination.parse_page(page))}
  end

  def handle_event("edit_member_role", %{"member-id" => member_id}, socket) do
    case get_membership(member_id, socket.assigns.current_user) do
      {:ok, member} ->
        socket =
          socket
          |> assign(:editing_member_id, member_id)
          |> assign(:editing_member_role, to_string(member.role))
          |> assign(:editing_member_view_unmasked, member.view_unmasked == true)
          |> assign(:edit_member_errors, [])
          |> assign(:masking_access, UnmaskedAccess.gate_on?())

        {:noreply, socket}

      _ ->
        notify_parent({:error, "Member not found"})
        {:noreply, socket}
    end
  end

  def handle_event("cancel_edit_role", _params, socket) do
    {:noreply, close_member_editor(socket)}
  end

  # See "add_member_form_change": the row editor follows its role select.
  def handle_event("edit_member_form_change", params, socket) do
    socket =
      socket
      |> assign(:editing_member_role, params["role"] || socket.assigns.editing_member_role)
      |> assign(
        :editing_member_view_unmasked,
        submitted_flag(params, socket.assigns.editing_member_view_unmasked)
      )

    {:noreply, socket}
  end

  def handle_event(
        "update_member_role",
        %{"member-id" => member_id, "role" => role} = params,
        socket
      ) do
    if AlterneraProxy.Licensing.feature_enabled?(:multi_tenant) do
      current_user = socket.assigns.current_user
      attrs = UnmaskedAccess.put_submitted(%{role: String.to_existing_atom(role)}, params)

      case get_membership(member_id, current_user) do
        {:ok, membership} ->
          case UserTenantMembership.update(membership, attrs, actor: current_user) do
            {:ok, _updated_membership} ->
              socket =
                socket
                |> close_member_editor()
                |> load_members()

              notify_parent({:success, "Role updated successfully"})
              {:noreply, socket}

            {:error, error} ->
              Logger.error("Failed to update member role for #{member_id}: #{inspect(error)}")
              {:noreply, show_member_update_refusal(socket, error, params)}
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

  # Deliberately NOT license-gated (unlike add/update/toggle): removing a member
  # moves back toward the free-tier single-user shape, and must stay possible
  # after a license lapse.
  def handle_event("delete_member", %{"member-id" => member_id}, socket) do
    current_user = socket.assigns.current_user

    case get_membership(member_id, current_user) do
      {:ok, membership} ->
        # Don't allow deleting yourself
        if membership.user_id == current_user.id do
          notify_parent({:error, "You cannot remove yourself from the tenant"})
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
  end

  def handle_event("resend_invitation", %{"user-id" => user_id}, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    # The control is not rendered with email off; a hand-made event is told
    # the truth instead of "has been resent" for a mail nobody sends.
    if AlterneraProxy.SystemSettings.email_enabled?() do
      case get_membership_by_user(tenant.id, user_id, current_user) do
        {:ok, membership} when not is_nil(membership.user) ->
          resend_user_invitation(membership.user, current_user)
          notify_parent({:info, "Invitation email has been resent to #{membership.user.email}"})
          {:noreply, socket}

        _ ->
          notify_parent({:error, "User not found"})
          {:noreply, socket}
      end
    else
      Logger.warning(
        "Invitation for user #{user_id} in tenant #{tenant.id} not resent " <>
          "(requested by #{current_user.id}): email is disabled for this installation"
      )

      notify_parent({:error, NotificationHelpers.email_off_message("no invitation")})
      {:noreply, socket}
    end
  end

  def handle_event("toggle_member_status", %{"member-id" => member_id}, socket) do
    if AlterneraProxy.Licensing.feature_enabled?(:multi_tenant) do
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

  def handle_event("toggle_assistant_allowed", %{"member-id" => member_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant.id

    if assistant_chosen?(tenant_id) do
      toggle_assistant_allowed(socket, member_id)
    else
      Logger.warning(
        "Assistant access of member #{member_id} not changed by #{current_user.id}: " <>
          "tenant #{tenant_id} does not offer the assistant to chosen members"
      )

      notify_parent({:error, "This tenant does not offer the assistant to chosen members"})
      {:noreply, assign(socket, :assistant_chosen?, false)}
    end
  end

  defp toggle_assistant_allowed(socket, member_id) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant.id

    case get_membership(member_id, current_user) do
      {:ok, %{tenant_id: ^tenant_id} = membership} ->
        allowed? = membership.assistant_allowed != true

        case UserTenantMembership.update(membership, %{assistant_allowed: allowed?},
               actor: current_user
             ) do
          {:ok, _updated} ->
            Logger.info(
              "Assistant access of member #{member_id} in tenant #{tenant_id} set to " <>
                "#{allowed?} by #{current_user.id}"
            )

            notify_parent(
              {:success,
               if(allowed?,
                 do: "The member may now use the assistant",
                 else: "The member may no longer use the assistant"
               )}
            )

            {:noreply, load_members(socket)}

          {:error, error} ->
            Logger.error(
              "Failed to update assistant access of member #{member_id}: #{inspect(error)}"
            )

            notify_parent(
              {:error, "Failed to update assistant access: #{ErrorMessage.human(error)}"}
            )

            {:noreply, load_members(socket)}
        end

      other ->
        Logger.warning(
          "Assistant access of member #{member_id} not changed by #{current_user.id}: " <>
            "#{inspect(other)}"
        )

        notify_parent({:error, "Member not found"})
        {:noreply, socket}
    end
  end

  # Private helpers

  defp assistant_chosen?(tenant_id) do
    Availability.licensed?() and
      TenantConfig.get(tenant_id).users == :chosen
  end

  defp close_member_editor(socket) do
    socket
    |> assign(:editing_member_id, nil)
    |> assign(:editing_member_role, nil)
    |> assign(:editing_member_view_unmasked, false)
    |> assign(:edit_member_errors, [])
  end

  # The row editor stays open on what was submitted. A refusal of the flag is
  # shown on the checkbox; without the checkbox on the page (the gate is off,
  # so the event was hand-made) the toast names it.
  defp show_member_update_refusal(socket, error, params) do
    flag_errors = UnmaskedAccess.errors(error)
    field_shown? = socket.assigns.masking_access and flag_errors != []

    case UnmaskedAccess.general_message(error, field_shown?) do
      nil -> :ok
      message -> notify_parent({:error, "Failed to update role: #{message}"})
    end

    socket
    |> assign(:editing_member_role, params["role"])
    |> assign(
      :editing_member_view_unmasked,
      submitted_flag(params, socket.assigns.editing_member_view_unmasked)
    )
    |> assign(:edit_member_errors, if(field_shown?, do: flag_errors, else: []))
  end

  defp submitted_flag(params, current) do
    case UnmaskedAccess.submitted(params) do
      {:ok, value} -> value
      :unchanged -> current
    end
  end

  defp merge_add_member_form(socket, params) do
    form = socket.assigns.add_member_form
    ticked? = submitted_flag(params, form["view_unmasked"] == "true")

    %{
      "email" => params["email"] || form["email"],
      "role" => params["role"] || form["role"],
      "view_unmasked" => to_string(ticked?)
    }
  end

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
    send(self(), {:members_tab_notify, msg})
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
    # Authorization is skipped here because SharesTenantWithActor generates a filter
    # that Ash can't resolve in a LiveView context. Access is guarded at mount time
    # (tenant_admin or PRO super admin), and the explicit tenant_id filter below
    # ensures tenant isolation.
    query =
      UserTenantMembership
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.sort(joined_at: :asc)
      |> Ash.Query.select([
        :id,
        :user_id,
        :role,
        :joined_at,
        :disabled,
        :view_unmasked,
        :assistant_allowed
      ])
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
    Pagination.assign_page(socket, :members, socket.assigns.all_members, page)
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

  defp create_tenant_membership(user, tenant, attrs, current_user, socket) do
    case UserTenantMembership.create(
           Map.merge(attrs, %{user_id: user.id, tenant_id: tenant.id}),
           actor: current_user
         ) do
      {:ok, _membership} ->
        socket =
          socket
          |> assign(:show_add_member_modal, false)
          |> assign(:add_member_error, nil)
          |> assign(:add_member_flag_errors, [])
          |> load_members()

        notify_parent({:success, "Member added successfully"})
        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to add member to tenant #{tenant.id}: #{inspect(error)}")
        flag_errors = UnmaskedAccess.errors(error)
        field_shown? = socket.assigns.masking_access and flag_errors != []

        socket =
          socket
          |> assign(:add_member_error, format_membership_error(error, field_shown?))
          |> assign(:add_member_flag_errors, if(field_shown?, do: flag_errors, else: []))

        {:noreply, socket}
    end
  end

  # "was found", not "exists": a tenant admin's lookup only sees the accounts
  # the User read policy lets them see.
  @no_account_email_off "No account with that address was found, and this installation does " <>
                          "not send email, so nobody can be invited. A super admin must first " <>
                          "create the account, with a password, under Admin → Users."

  defp find_or_create_user(email, current_user, email_enabled) do
    # Try to find existing user by email using proper Ash query
    query =
      User
      |> Ash.Query.filter(email == ^email)
      |> Ash.Query.limit(1)

    case Ash.read(query, actor: current_user) do
      {:ok, []} when not email_enabled ->
        # See the moduledoc: an invited account nobody can sign in to is worse
        # than a refusal. The caller logs the reason.
        {:error, @no_account_email_off}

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
            # Creating the account is a super-admin action (`User` create
            # policy), so a plain tenant admin lands here with a Forbidden.
            {:error, "Failed to create user: #{ErrorMessage.human(error)}"}
        end

      {:ok, [user | _]} ->
        # User already exists
        {:ok, user}

      {:error, error} ->
        Logger.error("Failed to look up user by email for add-member: #{inspect(error)}")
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
        Logger.info("Sent invite/password setup email to #{inspect(to_string(user.email))}")
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to send invite email to #{inspect(to_string(user.email))}: #{inspect(error)}"
        )

        :error
    end
  end

  defp format_membership_error(error, flag_field_shown?) do
    cond do
      String.contains?(inspect(error), "user_tenant_memberships_user_id_tenant_id_index") ->
        "User is already a member of this tenant"

      String.contains?(inspect(error), "unique_constraint") ->
        "This user is already a member"

      match?(%Ash.Changeset{}, error) ->
        format_changeset_errors(error)

      true ->
        UnmaskedAccess.general_message(error, flag_field_shown?)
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

  # The template's label comes from the one formatter the rest of the UI uses;
  # a copy here is how the same role ends up under two names on two tabs.
  defp format_role(role), do: AlterneraProxyWeb.Layouts.format_role(role)
end
