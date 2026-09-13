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
        # Run multiple updates in sequence
        result =
          Enum.reduce_while(updates, {:ok, user}, fn {action, params},
                                                     {:ok, current_user_to_update} ->
            case Ash.update(current_user_to_update, params, action: action, actor: current_user) do
              {:ok, updated} -> {:cont, {:ok, updated}}
              {:error, error} -> {:halt, {:error, error}}
            end
          end)

        handle_update_result(socket, result)

      {action, update_params} ->
        result = Ash.update(user, update_params, action: action, actor: current_user)
        handle_update_result(socket, result)
    end
  end

  @impl true
  def handle_event("resend_confirmation", _params, socket) do
    user = socket.assigns.user
    current_user = socket.assigns.current_user

    if user.confirmed_at do
      {:noreply,
       push_event(socket, "notification", %{
         type: "warning",
         message: "User email is already confirmed"
       })}
    else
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
  end

  @impl true
  def handle_event("send_password_reset", _params, socket) do
    if ReactiveProxy.Licensing.feature_enabled?(:multi_user) do
      send_password_reset(socket)
    else
      # The gated action answers :ok in free mode on purpose (the public
      # forgot-password endpoint must not reveal anything), but an admin
      # clicking this button deserves the truth: nothing is sent.
      Logger.warning(
        "Free-mode: password reset for #{socket.assigns.user.email} not sent " <>
          "(email-based reset is disabled; use the console reset command)"
      )

      {:noreply,
       push_event(socket, "notification", %{
         type: "error",
         message:
           "Email-based password reset is off on this installation. " <>
             "Reset the admin password from the server console instead " <>
             "(mix reactive_proxy.reset_admin_password)."
       })}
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

  defp handle_update_result(socket, {:ok, updated_user}) do
    socket =
      socket
      |> assign(:user, updated_user)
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
