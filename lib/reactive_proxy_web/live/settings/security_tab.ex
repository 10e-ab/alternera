defmodule ReactiveProxyWeb.Settings.SecurityTab do
  @moduledoc """
  Security settings tab for Settings.
  Handles password change, email change and SSL certificate download.
  """
  use ReactiveProxyWeb, :live_component
  require Logger
  import ReactiveProxyWeb.NotificationHelpers

  @impl true
  def mount(socket) do
    {:ok, assign(socket, :initialized, false)}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:current_user, assigns.current_user)
      |> maybe_initialize()

    {:ok, socket}
  end

  defp maybe_initialize(socket) do
    if socket.assigns.initialized do
      socket
    else
      password_form_data = %{
        "current_password" => "",
        "password" => "",
        "password_confirmation" => ""
      }

      socket
      |> assign(:initialized, true)
      |> assign(:password_form, to_form(password_form_data))
      |> assign(:email_form, to_form(blank_email_form_data()))
      |> assign(:email_confirmation_sent_to, nil)
    end
  end

  defp blank_email_form_data do
    %{"email" => "", "current_password" => ""}
  end

  @impl true
  def handle_event("change_password", %{"password_form" => params}, socket) do
    current_user = socket.assigns.current_user

    # Reload the user to ensure we have the hashed_password field
    # Using actor: current_user respects the User policy which allows users to read themselves
    case Ash.get(ReactiveProxy.Accounts.User, current_user.id, actor: current_user) do
      {:ok, user_with_password} ->
        # Policy allows users to change their own password via :change_password action
        case Ash.update(user_with_password, params, action: :change_password, actor: current_user) do
          {:ok, _updated_user} ->
            # log_out_everywhere revoked this session too; the parent LiveView
            # sends the user to sign in with the new password (a component's
            # own flash is dropped, so the parent puts it).
            send(self(), {:security_tab_notify, :password_changed})
            {:noreply, socket}

          {:error, %Ash.Error.Invalid{errors: errors}} ->
            error_messages =
              errors
              |> Enum.map_join(", ", fn error ->
                field = Map.get(error, :field) || "password"
                message = Map.get(error, :message) || "Invalid input"
                "#{Phoenix.Naming.humanize(to_string(field))}: #{message}"
              end)

            Logger.warning(
              "Password change validation error for user #{current_user.id}: #{error_messages}"
            )

            {:noreply, notify_error(socket, error_messages)}

          {:error,
           %Ash.Error.Forbidden{errors: [%AshAuthentication.Errors.AuthenticationFailed{}]}} ->
            Logger.warning(
              "Failed password change attempt for user #{current_user.id}: incorrect current password"
            )

            {:noreply, notify_error(socket, "Current password is incorrect")}

          {:error, error} ->
            Logger.error("Password change error: #{inspect(error)}")
            {:noreply, notify_error(socket, "Failed to change password. Please try again.")}
        end

      {:error, error} ->
        Logger.error("Failed to load user data for #{current_user.id}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to load user data")}
    end
  end

  def handle_event("change_email", %{"email_form" => params}, socket) do
    current_user = socket.assigns.current_user

    # A phx-submit payload is whatever the client put on the socket, not what
    # a browser's <form> would have produced: an input named
    # `email_form[email][x]` arrives as %{"email" => %{"x" => "1"}}, and
    # String.trim/1 would raise on it. A LiveComponent runs in its parent's
    # process, so that would take the whole Settings page down rather than
    # this card. Same defence as Preparations.FreeModeAdminSignIn applies to
    # the sign-in argument — never assume a raw param is a string.
    new_email =
      case Map.get(params, "email", "") do
        value when is_binary(value) -> String.trim(value)
        _other -> ""
      end

    # Submit the trimmed address, not the raw one. `:email` is a ci_string,
    # which does not trim, and a phx-submit payload is whatever the client
    # sent — not what a browser's type="email" would have sanitised. Passing
    # `params` through meant surrounding whitespace was stored in the pending
    # confirmation and mailed to, while the toast below reported the trimmed
    # address: the user would be told about a cleaner address than the one
    # actually queued.
    params = Map.put(params, "email", new_email)

    # Clear any notice left over from an earlier submission before re-running.
    socket = assign(socket, :email_confirmation_sent_to, nil)

    # Reload the user so the action sees hashed_password; actor: current_user
    # satisfies the policy that lets a user read and update themselves.
    case Ash.get(ReactiveProxy.Accounts.User, current_user.id, actor: current_user) do
      {:ok, user_with_password} ->
        case Ash.update(user_with_password, params, action: :change_email, actor: current_user) do
          {:ok, _user} ->
            # The stored address does NOT change here: :change_email emails a
            # confirmation link to the new address and applies the change when
            # that link is clicked. Say exactly that — a component's own flash
            # is dropped, so notify_* (push_event toast) is the channel.
            {:noreply,
             socket
             |> assign(:email_confirmation_sent_to, new_email)
             |> assign(:email_form, to_form(blank_email_form_data()))
             |> notify_success(
               "Confirmation link sent to #{new_email}. Your current address stays active until you click it."
             )}

          # A rejected address or a wrong password is ordinary user input, not
          # a fault: warning, like the password card above, so a typo does not
          # land in logs/error.log.
          {:error, %Ash.Error.Invalid{errors: errors} = error} ->
            Logger.warning(
              "Email change validation error for user #{current_user.id}: #{inspect(error)}"
            )

            {:noreply, notify_error(socket, email_error_message(errors))}

          {:error,
           %Ash.Error.Forbidden{errors: [%AshAuthentication.Errors.AuthenticationFailed{}]}} ->
            Logger.warning(
              "Failed email change attempt for user #{current_user.id}: incorrect current password"
            )

            {:noreply, notify_error(socket, "Current password is incorrect")}

          {:error, error} ->
            Logger.error("Email change error for user #{current_user.id}: #{inspect(error)}")

            {:noreply, notify_error(socket, "Failed to change email address. Please try again.")}
        end

      {:error, error} ->
        Logger.error("Failed to load user data for #{current_user.id}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to load user data")}
    end
  end

  # Renders Ash errors as text for the user; never show the raw struct.
  # :change_email carries one Ash.Changeset.filter — the cooldown — so a stale
  # record here means a concurrent request won the race and the throttle
  # refused this one. Say that, rather than passing the raw error through:
  # StaleRecord's own message is "Attempted to update stale record of
  # ReactiveProxy.Accounts.User with filter: ...", which tells the reader
  # nothing and puts a module name and a filter expression on the screen.
  defp email_error_message(errors) do
    if Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1)) do
      "Wait a minute before requesting another email change"
    else
      humanize_ash_errors(errors, "email")
    end
  end

  defp humanize_ash_errors(errors, default_field) do
    messages =
      errors
      |> Enum.map(fn error ->
        field = Map.get(error, :field) || default_field
        message = Map.get(error, :message)

        if is_binary(message) and message != "" do
          "#{Phoenix.Naming.humanize(to_string(field))}: #{message}"
        end
      end)
      |> Enum.reject(&is_nil/1)

    case messages do
      [] -> "Failed to change email address. Please check the form and try again."
      messages -> Enum.join(messages, ", ")
    end
  end
end
