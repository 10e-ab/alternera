defmodule ReactiveProxyWeb.UserShowLive do
  @moduledoc """
  LiveView for displaying and editing a single user's details and tenant memberships.
  Only accessible to super administrators.
  """

  use ReactiveProxyWeb, :live_view

  import ReactiveProxyWeb.ReactiveActionLink
  import ReactiveProxyWeb.NotificationHelpers

  alias AshAuthentication.AddOn.Confirmation
  alias AshAuthentication.Info, as: AuthInfo
  alias ReactiveProxy.Accounts.User
  alias ReactiveProxy.Accounts.User.Senders.SendNewUserConfirmationEmail
  alias ReactiveProxy.Admin
  alias ReactiveProxyWeb.Live.Shared.AdminReturn
  alias ReactiveProxyWeb.Settings.Shared.TimezoneHelpers

  require Ash.Query
  require Logger

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(%{"id" => user_id} = params, _session, socket) do
    current_user = socket.assigns.current_user

    # The read policy also admits a tenant admin who shares a tenant with the
    # user, but every action on this page is a super-admin one; gate the page
    # the way the Admin Panel does instead of offering buttons that all fail.
    if current_user.is_super_admin and
         ReactiveProxy.Licensing.feature_enabled?(:super_admin_bypass) do
      mount_user(user_id, params, socket)
    else
      socket =
        socket
        |> notify_error("You must be a super admin to access this page")
        |> redirect(to: ~p"/")

      {:ok, socket}
    end
  end

  defp mount_user(user_id, params, socket) do
    current_user = socket.assigns.current_user

    case load_user(user_id, current_user) do
      {:ok, user} ->
        # Build current_uri from params to preserve query params
        current_uri = build_user_uri(user_id, params)
        query_string = get_query_string(current_uri)

        socket =
          socket
          |> assign(:page_title, "User: #{user.email}")
          |> assign(:current_scope, :admin)
          |> assign(:current_user, current_user)
          |> assign(:current_uri, current_uri)
          |> assign(:query_string, query_string)
          |> assign(:user, user)
          |> assign(:admin_alias_at_risk?, admin_alias_at_risk?(user))
          # Read once per mount. With email off nothing is ever confirmed or
          # mailed, so the confirmation status and both email actions go.
          |> assign(:email_enabled, ReactiveProxy.SystemSettings.email_enabled?())
          |> assign(:show_set_password_modal, false)
          |> assign(:set_password_errors, %{})
          |> assign(:tenant_memberships, user.tenant_memberships || [])
          |> assign(:editing_section, nil)
          |> assign(:form_data, %{})
          |> assign(:error, nil)
          |> assign(:timezone_options, TimezoneHelpers.get_timezone_options())

        {:ok, socket}

      {:error, :forbidden} ->
        socket =
          socket
          |> notify_error("You don't have permission to view this user")
          |> redirect(to: ~p"/")

        {:ok, socket}

      {:error, error} ->
        Logger.error("Failed to load user #{user_id}: #{inspect(error)}")

        socket =
          socket
          |> notify_error("User not found")
          |> redirect(to: ~p"/admin")

        {:ok, socket}
    end
  end

  @impl true
  def handle_params(params, _url, socket) do
    # Update current_uri to preserve query params for navbar navigation
    user_id = socket.assigns.user.id
    current_uri = build_user_uri(user_id, params)
    query_string = get_query_string(current_uri)

    socket =
      socket
      |> assign(:current_uri, current_uri)
      |> assign(:query_string, query_string)

    {:noreply, socket}
  end

  # Inline editing events
  @impl true
  def handle_event("edit_section", %{"section" => section}, socket) do
    form_data = build_section_form_data(section, socket.assigns.user)

    socket =
      socket
      |> assign(:editing_section, section)
      |> assign(:form_data, form_data)
      |> assign(:error, nil)

    {:noreply, socket}
  end

  @impl true
  def handle_event("cancel_edit", _params, socket) do
    socket =
      socket
      |> assign(:editing_section, nil)
      |> assign(:form_data, %{})
      |> assign(:error, nil)

    {:noreply, socket}
  end

  @impl true
  def handle_event("update_form", %{"form" => form_params}, socket) do
    socket = assign(socket, :form_data, form_params)
    {:noreply, socket}
  end

  @impl true
  def handle_event("save_section", %{"form" => form_params}, socket) do
    user = socket.assigns.user
    current_user = socket.assigns.current_user
    section = socket.assigns.editing_section

    case build_section_update_params(section, form_params) do
      {:multi_update, updates} ->
        handle_update_result(socket, apply_updates(user, updates, current_user))

      {action, update_params} ->
        result = Ash.update(user, update_params, action: action, actor: current_user)
        handle_update_result(socket, result)
    end
  end

  @impl true
  def handle_event("resend_confirmation", _params, socket) do
    user = socket.assigns.user
    current_user = socket.assigns.current_user

    cond do
      # The button is not rendered with email off; a hand-made event still
      # gets the truth rather than a "sent" toast for a mail nobody sends.
      not ReactiveProxy.SystemSettings.email_enabled?() ->
        Logger.warning(
          "Confirmation email for user #{user.id} not sent (requested by #{current_user.id}): " <>
            "email is disabled for this installation"
        )

        {:noreply, notify_error(socket, email_off_message())}

      user.confirmed_at ->
        {:noreply,
         push_event(socket, "notification", %{
           type: "warning",
           message: "User email is already confirmed"
         })}

      true ->
        resend_confirmation(socket, user, current_user)
    end
  end

  @impl true
  def handle_event("send_password_reset", _params, socket) do
    cond do
      not ReactiveProxy.Licensing.feature_enabled?(:multi_user) ->
        # The gated action answers :ok in free mode on purpose (the public
        # forgot-password endpoint must not reveal anything), but an admin
        # clicking this button deserves the truth: nothing is sent.
        Logger.warning(
          "Free-mode: password reset for #{socket.assigns.user.email} not sent " <>
            "(email-based reset is disabled; use the console reset command)"
        )

        {:noreply,
         notify_error(
           socket,
           "Email-based password reset is off on this installation. " <>
             "Reset the admin password from the server console instead " <>
             "(mix reactive_proxy.reset_admin_password)."
         )}

      # Same reasoning with the gate on but email switched off: the request
      # action would answer :ok and send nothing.
      not ReactiveProxy.SystemSettings.email_enabled?() ->
        Logger.warning(
          "Password reset for user #{socket.assigns.user.id} not sent " <>
            "(requested by #{socket.assigns.current_user.id}): email is disabled for this installation"
        )

        {:noreply, notify_error(socket, email_off_message())}

      true ->
        send_password_reset(socket)
    end
  end

  # Set Password (`:admin_set_password`): a super admin sets ANOTHER user's
  # password — with email off, the only recovery for a forgotten one. Every
  # event re-checks what the button's visibility checks; the hidden button is
  # not the guard. The typed password is never assigned: it is read from the
  # submit payload, handed to the action, and dropped.
  @impl true
  def handle_event("show_set_password_modal", _params, socket) do
    if set_password_allowed?(socket.assigns.current_user, socket.assigns.user) do
      {:noreply,
       socket |> assign(:show_set_password_modal, true) |> assign(:set_password_errors, %{})}
    else
      {:noreply, refuse_set_password(socket)}
    end
  end

  @impl true
  def handle_event("hide_set_password_modal", _params, socket) do
    {:noreply,
     socket |> assign(:show_set_password_modal, false) |> assign(:set_password_errors, %{})}
  end

  @impl true
  def handle_event("set_password", params, socket) do
    if set_password_allowed?(socket.assigns.current_user, socket.assigns.user) do
      set_password(socket, params)
    else
      {:noreply, refuse_set_password(socket)}
    end
  end

  # Admin actions
  @impl true
  def handle_event("toggle_super_admin", _params, socket) do
    user = socket.assigns.user
    current_user = socket.assigns.current_user

    # Prevent self-modification (this is a business rule, not an auth check)
    if user.id == current_user.id do
      {:noreply, notify_error(socket, "Cannot modify your own admin status")}
    else
      case Ash.update(user, %{is_super_admin: !user.is_super_admin},
             action: :update_admin_status,
             actor: current_user
           ) do
        {:ok, updated_user} ->
          socket =
            socket
            |> assign(:user, updated_user)
            |> notify_success("User admin status updated successfully")

          {:noreply, socket}

        {:error, %Ash.Error.Forbidden{} = error} ->
          Logger.warning(
            "Unauthorized admin status change attempt by #{current_user.id}: #{inspect(error)}"
          )

          {:noreply, notify_error(socket, "You don't have permission to change admin status")}

        {:error, error} ->
          Logger.error("Failed to update user admin status: #{inspect(error)}")
          {:noreply, notify_error(socket, "Failed to update user admin status")}
      end
    end
  end

  @impl true
  def handle_event("toggle_user_disabled", _params, socket) do
    user = socket.assigns.user
    current_user = socket.assigns.current_user

    # Prevent self-modification (this is a business rule, not an auth check)
    if user.id == current_user.id do
      {:noreply, notify_error(socket, "Cannot modify your own account status")}
    else
      case Ash.update(user, %{disabled: !user.disabled},
             action: :update_admin_status,
             actor: current_user
           ) do
        {:ok, updated_user} ->
          action = if user.disabled, do: "enabled", else: "disabled"

          socket =
            socket
            |> assign(:user, updated_user)
            |> notify_success("User account #{action} successfully")

          {:noreply, socket}

        {:error, %Ash.Error.Forbidden{} = error} ->
          Logger.warning(
            "Unauthorized user disable attempt by #{current_user.id}: #{inspect(error)}"
          )

          {:noreply, notify_error(socket, "You don't have permission to disable users")}

        {:error, error} ->
          Logger.error("Failed to update user disabled status: #{inspect(error)}")
          {:noreply, notify_error(socket, "Failed to update user status")}
      end
    end
  end

  @impl true
  def handle_event("delete_user", _params, socket) do
    user = socket.assigns.user
    current_user = socket.assigns.current_user

    # Prevent self-deletion (this is a business rule, not an auth check)
    if user.id == current_user.id do
      {:noreply, notify_error(socket, "Cannot delete your own account")}
    else
      case Ash.destroy(user, actor: current_user) do
        :ok ->
          socket =
            socket
            |> notify_success("User deleted successfully")
            |> redirect(to: ~p"/admin")

          {:noreply, socket}

        {:error, %Ash.Error.Forbidden{} = error} ->
          Logger.warning(
            "Unauthorized user delete attempt by #{current_user.id}: #{inspect(error)}"
          )

          {:noreply, notify_error(socket, "You don't have permission to delete users")}

        {:error, error} ->
          Logger.error("Failed to delete user: #{inspect(error)}")
          {:noreply, notify_error(socket, "Failed to delete user")}
      end
    end
  end

  @impl true
  def handle_event("toggle_membership_disabled", %{"membership_id" => membership_id}, socket) do
    membership = Enum.find(socket.assigns.tenant_memberships, &(&1.id == membership_id))
    toggle_membership_status(socket, membership, socket.assigns.current_user)
  end

  # Private helpers

  @doc false
  # Also what the template shows the Set Password button by. The action
  # checks the same three things again (policy + validation).
  def set_password_allowed?(viewer, user) do
    viewer.is_super_admin == true and viewer.id != user.id and
      ReactiveProxy.Licensing.feature_enabled?(:multi_user)
  end

  defp refuse_set_password(socket) do
    %{current_user: viewer, user: user} = socket.assigns

    Logger.warning(
      "Refused set_password for user #{user.id} requested by #{viewer.id}: " <>
        "needs a super admin, the multi_user licensing gate, and a target other than the viewer"
    )

    socket
    |> assign(:show_set_password_modal, false)
    |> notify_error(
      if(viewer.id == user.id,
        do: "Use Change Password under Settings → Security to change your own password",
        else: "You don't have permission to set this user's password"
      )
    )
  end

  defp set_password(socket, params) do
    %{current_user: viewer, user: user} = socket.assigns

    # A phx-submit payload is whatever the client sent: only binaries go on.
    args = %{
      password: binary_param(params, "password"),
      password_confirmation: binary_param(params, "password_confirmation")
    }

    case Ash.update(user, args, action: :admin_set_password, actor: viewer) do
      {:ok, _updated} ->
        {:noreply,
         socket
         |> assign(:show_set_password_modal, false)
         |> assign(:set_password_errors, %{})
         |> reload_user_after_set_password()
         |> notify_success(
           "Password set for #{user.email}. They must choose a new one at next sign-in."
         )}

      {:error, %Ash.Error.Forbidden{} = error} ->
        Logger.warning(
          "Unauthorized set_password for user #{user.id} by #{viewer.id}: #{inspect(error)}"
        )

        {:noreply,
         socket
         |> assign(:show_set_password_modal, false)
         |> notify_error("You don't have permission to set this user's password")}

      # A mismatch or a short password is ordinary input, not a fault. The
      # error structs carry field names and messages, never the values
      # (both arguments are `sensitive?`).
      {:error, %Ash.Error.Invalid{errors: errors} = error} ->
        Logger.warning(
          "set_password for user #{user.id} by #{viewer.id} rejected: " <>
            ReactiveProxy.ErrorMessage.human(error)
        )

        {:noreply, assign(socket, :set_password_errors, set_password_errors(error, errors))}

      {:error, error} ->
        Logger.error(
          "Failed to set password for user #{user.id} by #{viewer.id}: #{inspect(error)}"
        )

        {:noreply,
         assign(socket, :set_password_errors, %{
           base: "Failed to set the password — see the server logs for details"
         })}
    end
  end

  defp binary_param(params, key) do
    case get_in(params, ["set_password", key]) do
      value when is_binary(value) -> value
      _other -> nil
    end
  end

  @set_password_fields [:password, :password_confirmation]

  # %{password: msg, password_confirmation: msg, base: msg} — whichever apply.
  defp set_password_errors(error, errors) do
    {fielded, other} =
      Enum.split_with(errors, &(is_map(&1) and Map.get(&1, :field) in @set_password_fields))

    by_field =
      fielded
      |> Enum.group_by(& &1.field, &set_password_field_message/1)
      |> Map.new(fn {field, messages} -> {field, Enum.join(messages, ", ")} end)

    case other do
      [] -> by_field
      _ -> Map.put(by_field, :base, ReactiveProxy.ErrorMessage.human(%{error | errors: other}))
    end
  end

  defp set_password_field_message(%{message: message} = error) when is_binary(message) do
    error
    |> Map.get(:vars, [])
    |> Enum.reduce(message, fn
      {key, value}, acc when is_binary(value) or is_number(value) or is_atom(value) ->
        String.replace(acc, "%{#{key}}", to_string(value))

      _other, acc ->
        acc
    end)
  end

  defp set_password_field_message(_error), do: "is invalid"

  # The action set must_change_password and ended the target's sessions; show
  # the page as the database now has it.
  defp reload_user_after_set_password(socket) do
    case load_user(socket.assigns.user.id, socket.assigns.current_user) do
      {:ok, reloaded} ->
        socket
        |> assign(:user, reloaded)
        |> assign(:tenant_memberships, reloaded.tenant_memberships || [])

      {:error, error} ->
        Logger.error(
          "Failed to reload user #{socket.assigns.user.id} after set_password: #{inspect(error)}"
        )

        socket
    end
  end

  defp email_off_message do
    "Email is off on this installation, so nothing was sent. " <>
      "Turn it on under Admin → System to send mail."
  end

  defp resend_confirmation(socket, user, current_user) do
    case send_confirmation_email(user, current_user) do
      {:ok, _} ->
        {:noreply,
         push_event(socket, "notification", %{
           type: "success",
           message: "Confirmation email sent to #{user.email}"
         })}

      {:error, reason} ->
        Logger.error("Failed to send confirmation email: #{inspect(reason)}")

        {:noreply,
         push_event(socket, "notification", %{
           type: "error",
           message: "Failed to send confirmation email"
         })}
    end
  end

  defp send_password_reset(socket) do
    user = socket.assigns.user
    current_user = socket.assigns.current_user

    input =
      User
      |> Ash.ActionInput.for_action(:request_password_reset_token, %{email: user.email})

    # Password reset action is bypassed by AshAuthenticationInteraction
    case Ash.run_action(input, actor: current_user) do
      :ok ->
        {:noreply,
         push_event(socket, "notification", %{
           type: "success",
           message: "Password reset email sent to #{user.email}"
         })}

      {:error, %Ash.Error.Forbidden{} = error} ->
        Logger.warning(
          "Unauthorized password reset attempt by #{current_user.id}: #{inspect(error)}"
        )

        {:noreply,
         notify_error(socket, "You don't have permission to send password reset emails")}

      {:error, error} ->
        Logger.error("Failed to send password reset email: #{inspect(error)}")

        {:noreply,
         push_event(socket, "notification", %{
           type: "error",
           message: "Failed to send password reset email"
         })}
    end
  end

  # The User Details form spans two actions — `:update` for the profile and
  # `:update_preferences` for the display settings — and they have to land or
  # fail together.
  #
  # Run in sequence and unwrapped, as they were, a failure in the second one
  # left the first already committed: the operator was told the save failed
  # while the name and email had in fact changed, and because the error path
  # leaves `@user` on the record as it was loaded, the page went on showing
  # the old values until a reload. A lost edit is tolerable; silently moving
  # the signed-in super admin's own login address while reporting an error is
  # not, and this form can now do exactly that.
  #
  # `Ash.transact/3`, not `Ash.transaction/3`: it passes
  # `rollback_on_error?: true` to the data layer, so an `{:error, _}` returned
  # from the callback rolls the whole thing back without an explicit
  # `Ash.Changeset`/rollback dance. The callback hands back the BARE record on
  # success, because `Ash.transact/3` wraps whatever it returns in `{:ok, _}`
  # — returning `{:ok, user}` there would produce `{:ok, {:ok, user}}`. The
  # result shape is therefore still `{:ok, user} | {:error, error}`, which is
  # what `handle_update_result/2` already matches on.
  defp apply_updates(user, updates, actor) do
    Ash.transact(User, fn ->
      result =
        Enum.reduce_while(updates, {:ok, user}, fn {action, params}, {:ok, record} ->
          case Ash.update(record, params, action: action, actor: actor) do
            {:ok, updated} -> {:cont, {:ok, updated}}
            {:error, error} -> {:halt, {:error, error}}
          end
        end)

      case result do
        {:ok, updated} -> updated
        {:error, _error} = error -> error
      end
    end)
  end

  defp handle_update_result(socket, {:ok, updated_user}) do
    socket =
      socket
      |> assign(:user, updated_user)
      |> assign(:admin_alias_at_risk?, admin_alias_at_risk?(updated_user))
      |> maybe_refresh_current_user(updated_user)
      |> assign(:editing_section, nil)
      |> assign(:form_data, %{})
      |> assign(:error, nil)
      |> assign(:page_title, "User: #{updated_user.email}")
      |> notify_success("User updated successfully")

    {:noreply, socket}
  end

  defp handle_update_result(socket, {:error, error}) do
    Logger.error("Failed to update user: #{inspect(error)}")
    {:noreply, assign(socket, :error, format_update_error(error))}
  end

  # Editing your own account changes the record the layout, the navbar and
  # every other page read from `@current_user`. That assign is seeded once at
  # mount from the session, so without this the old address (and the old
  # timezone, which decides how timestamps are formatted) stays on screen
  # until the next full page load.
  defp maybe_refresh_current_user(socket, %User{id: id} = updated_user) do
    if socket.assigns.current_user.id == id do
      assign(socket, :current_user, updated_user)
    else
      socket
    end
  end

  # True when this is the account the `admin` username resolves to AND it is
  # still on the address the seeds gave it — the exact pair of conditions
  # `Preparations.FreeModeAdminSignIn` accepts `admin` under. Editing the
  # address away from the seeded one is what ends that, so say so before the
  # operator saves rather than after they cannot sign in.
  defp admin_alias_at_risk?(%User{} = user) do
    seeded? = String.downcase(to_string(user.email)) == String.downcase(Admin.seeded_email())

    seeded? and
      case Admin.super_admin() do
        {:ok, %User{id: id}} -> id == user.id
        {:error, _reason} -> false
      end
  end

  defp build_section_form_data("user_details", user) do
    %{
      "name" => user.name || "",
      "email" => to_string(user.email),
      "timezone" => user.timezone || "UTC",
      "auto_pause_on_expand" => to_string(user.auto_pause_on_expand || false)
    }
  end

  defp build_section_form_data(_section, _user), do: %{}

  defp build_section_update_params("user_details", params) do
    # We need to update both basic info and preferences
    # Return a tuple indicating we need to run multiple updates
    {:multi_update,
     [
       {:update, %{name: params["name"], email: params["email"]}},
       {:update_preferences,
        %{
          timezone: params["timezone"],
          auto_pause_on_expand: params["auto_pause_on_expand"] == "true"
        }}
     ]}
  end

  defp build_section_update_params(_section, _params), do: {:update, %{}}

  defp send_confirmation_email(user, current_user) do
    # Get the confirmation strategy
    {:ok, strategy} = AuthInfo.strategy(User, :confirm_new_user)

    # Create a changeset for the user (needed for token generation)
    changeset = Ash.Changeset.for_update(user, :update, %{}, actor: current_user)

    # Generate a confirmation token
    case Confirmation.confirmation_token(strategy, changeset, user) do
      {:ok, token} ->
        # Mailer.deliver! returns %{id: ...} on success, wrap it
        result = SendNewUserConfirmationEmail.send(user, token, %{})
        {:ok, result}

      {:error, error} ->
        {:error, error}
    end
  end

  defp format_update_error(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, ", ", fn
      %{field: field, message: message} -> "#{field}: #{message}"
      %{message: message} -> message
      _ -> "Unknown error"
    end)
  end

  defp format_update_error(_error), do: "Failed to update user"

  defp toggle_membership_status(socket, nil, _actor) do
    {:noreply, notify_error(socket, "Membership not found")}
  end

  defp toggle_membership_status(socket, membership, actor) do
    case Ash.update(membership, %{disabled: !membership.disabled},
           action: :update,
           actor: actor
         ) do
      {:ok, _updated} ->
        reload_user_after_toggle(socket, membership, actor)

      {:error, %Ash.Error.Forbidden{} = error} ->
        Logger.warning("Unauthorized membership toggle attempt: #{inspect(error)}")
        {:noreply, notify_error(socket, "You don't have permission to modify memberships")}

      {:error, error} ->
        handle_toggle_error(socket, error)
    end
  end

  defp reload_user_after_toggle(socket, membership, actor) do
    case load_user(socket.assigns.user.id, actor) do
      {:ok, updated_user} ->
        action = if membership.disabled, do: "enabled", else: "disabled"

        socket =
          socket
          |> assign(:user, updated_user)
          |> assign(:tenant_memberships, updated_user.tenant_memberships || [])
          |> notify_success("Membership #{action} successfully")

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to reload user #{socket.assigns.user.id}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to reload user data")}
    end
  end

  defp handle_toggle_error(socket, error) do
    Logger.error("Failed to toggle membership status: #{inspect(error)}")
    {:noreply, notify_error(socket, "Failed to update membership status")}
  end

  defp load_user(user_id, actor) do
    query =
      User
      |> Ash.Query.filter(id == ^user_id)
      |> Ash.Query.load(tenant_memberships: [:tenant])

    case Ash.read(query, actor: actor) do
      {:ok, [user]} -> {:ok, user}
      {:ok, []} -> {:error, :not_found}
      {:error, %Ash.Error.Forbidden{}} -> {:error, :forbidden}
      {:error, error} -> {:error, error}
    end
  end

  defp build_user_uri(user_id, params) do
    # Stamp the user id into the query so the navbar can carry it to other
    # pages and bring "Admin" back here instead of to the list (see AdminReturn).
    query_params =
      params
      |> Map.drop(["id"])
      |> AdminReturn.stamp_user(user_id)
      |> Enum.reject(fn
        {_key, list} when is_list(list) -> list == []
        {_key, ""} -> true
        {_key, nil} -> true
        {_key, _value} -> false
      end)
      |> Map.new()

    if map_size(query_params) > 0 do
      "/users/#{user_id}?" <> SafeParams.encode_query(query_params)
    else
      "/users/#{user_id}"
    end
  end

  defp get_query_string(current_uri) when is_binary(current_uri) do
    uri = URI.parse(current_uri)
    if uri.query, do: "?" <> uri.query, else: ""
  end
end
