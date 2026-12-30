defmodule AlterneraWeb.Settings.SecurityTab do
  @moduledoc """
  The Settings page's sign-in pages (`page`): **Password** (`password`) and
  **Email address** (`email`, with `:multi_user` only, as the
  `:change_email` action is gated). Both are explicit forms with a button:
  each asks for the current password, so neither saves on change.

  ## Email change with email disabled

  `@email_enabled` is `Alternera.SystemSettings.email_enabled?/0`, read
  once when the component initializes. With email on, `:change_email` mails a
  confirmation link and the stored address only moves when it is clicked.
  With email off nobody can prove that they read the new address: a super
  admin's own is applied as it is written, and everyone else is told, in
  place of the form, that a super admin changes addresses.

  For a super admin with email off the action applies the new address in
  place of mailing (see `User.Senders.SendEmailChangeConfirmationEmail`)
  — but still RETURNS the pre-confirm struct. This component therefore
  reloads the user, and hands the parent the new address with
  `{:user_updated, user}` so the sidebar and every other tab show it. The
  session survives: its token's subject is the user id
  (`AshAuthentication.user_to_subject/1` is built from the primary key), not
  the email.
  """
  use AlterneraWeb, :live_component
  require Logger
  import AlterneraWeb.NotificationHelpers

  alias Alternera.Accounts.Errors.SignInThrottled
  alias Alternera.Email.DeliveryError
  alias Alternera.ErrorMessage
  alias AshAuthentication.Errors.AuthenticationFailed

  @impl true
  def mount(socket) do
    {:ok, assign(socket, :initialized, false)}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:current_user, assigns.current_user)
      |> assign(:page, Map.get(assigns, :page, "password"))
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
      |> assign(:email_enabled, Alternera.SystemSettings.email_enabled?())
      |> assign(:email_change_licensed, email_change_licensed?())
    end
  end

  # The email address is a login only on a multi-user installation; the Free
  # tier signs its single admin in by username (see SignInLive).
  defp email_change_licensed?,
    do: Alternera.Licensing.feature_enabled?(:multi_user)

  defp blank_email_form_data do
    %{"email" => "", "current_password" => ""}
  end

  @impl true
  def handle_event("change_password", %{"password_form" => params}, socket) do
    current_user = socket.assigns.current_user

    # Reload the user to ensure we have the hashed_password field
    # Using actor: current_user respects the User policy which allows users to read themselves
    case Ash.get(Alternera.Accounts.User, current_user.id, actor: current_user) do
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

            {:noreply, password_toast(socket, :error, error_messages)}

          # A wrong current password comes as a Forbidden, alongside any
          # other refusal of the same submit (a confirmation that does not
          # match), so it is looked for among the errors.
          {:error, %Ash.Error.Forbidden{errors: errors} = error} ->
            if Enum.any?(errors, &is_struct(&1, AuthenticationFailed)) do
              Logger.warning(
                "Failed password change attempt for user #{current_user.id}: " <>
                  ErrorMessage.loggable(error, params)
              )

              {:noreply, password_toast(socket, :error, "Current password is incorrect")}
            else
              Logger.error(
                "Password change refused for user #{current_user.id}: " <>
                  ErrorMessage.loggable(error, params)
              )

              {:noreply, password_toast(socket, :error, refusal(error))}
            end

          {:error, error} ->
            Logger.error(
              "Password change error for user #{current_user.id}: " <>
                ErrorMessage.loggable(error, params)
            )

            {:noreply,
             password_toast(socket, :error, "Failed to change password. Please try again.")}
        end

      {:error, error} ->
        Logger.error("Failed to load user data for #{current_user.id}: #{inspect(error)}")
        {:noreply, password_toast(socket, :error, "Failed to load user data")}
    end
  end

  def handle_event("change_email", %{"email_form" => params}, socket) do
    if email_change_licensed?() do
      change_email(socket, params)
    else
      Logger.warning(
        "Refused email change for user #{socket.assigns.current_user.id}: :multi_user feature not licensed"
      )

      {:noreply,
       email_toast(socket, :error, "Licensing does not cover changing your email address")}
    end
  end

  defp change_email(socket, params) do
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
    case Ash.get(Alternera.Accounts.User, current_user.id, actor: current_user) do
      {:ok, user_with_password} ->
        user_with_password
        |> request_email_change(params, current_user)
        |> email_change_result(socket, new_email, current_user)

      {:error, error} ->
        Logger.error("Failed to load user data for #{current_user.id}: #{inspect(error)}")
        {:noreply, email_toast(socket, :error, "Failed to load user data")}
    end
  end

  defp email_change_result({:ok, _user}, socket, new_email, _current_user) do
    # What "ok" means depends on whether this installation sends mail,
    # and the sender decided that with a fresh read — so ask the same
    # question fresh here rather than trusting the mount-time assign.
    if Alternera.SystemSettings.email_enabled?() do
      # The stored address does NOT change here: :change_email emails a
      # confirmation link to the new address and applies the change when
      # that link is clicked. Say exactly that — a component's own flash
      # is dropped, so a toast (email_toast/3) is the channel.
      {:noreply,
       socket
       |> assign(:email_enabled, true)
       |> assign(:email_confirmation_sent_to, new_email)
       |> assign(:email_form, to_form(blank_email_form_data()))
       |> email_toast(
         :success,
         "Confirmation link sent to #{new_email}. Your current address stays active until you click it."
       )}
    else
      {:noreply, socket |> assign(:email_enabled, false) |> email_applied(new_email)}
    end
  end

  # A rejected address or a wrong password is ordinary user input, not
  # a fault: warning, like the password card above, so a typo does not
  # land in logs/error.log.
  defp email_change_result(
         {:error, %Ash.Error.Invalid{errors: errors} = error},
         socket,
         _new_email,
         current_user
       ) do
    Logger.warning("Email change validation error for user #{current_user.id}: #{inspect(error)}")

    {:noreply, email_toast(socket, :error, email_error_message(errors))}
  end

  defp email_change_result(
         {:error, %Ash.Error.Forbidden{errors: [%AuthenticationFailed{}]}},
         socket,
         _new_email,
         current_user
       ) do
    Logger.warning(
      "Failed email change attempt for user #{current_user.id}: incorrect current password"
    )

    {:noreply, email_toast(socket, :error, "Current password is incorrect")}
  end

  # The confirmation link could not be mailed (relay unreachable,
  # credentials missing, …). The sender raised inside the action's
  # transaction, so it rolled back: the address, the pending change
  # and the cooldown stamp are all as they were, and the user can try
  # again once mail works.
  defp email_change_result(
         {:error, %Ash.Error.Unknown{errors: errors} = error},
         socket,
         _new_email,
         current_user
       ) do
    case Enum.find(errors, &match?(%DeliveryError{}, &1)) do
      %DeliveryError{reason: reason} ->
        Logger.error(
          "Could not send the email-change confirmation for user #{current_user.id}; " <>
            "the address is unchanged: #{inspect(reason)}"
        )

        {:noreply,
         email_toast(
           socket,
           :error,
           "Could not send the confirmation email, so your address was not changed. " <>
             "Try again later, or ask an administrator to check the email settings."
         )}

      nil ->
        Logger.error("Email change error for user #{current_user.id}: #{inspect(error)}")

        {:noreply,
         email_toast(socket, :error, "Failed to change email address. Please try again.")}
    end
  end

  # Too many wrong current passwords, or a wrong one beside another refusal.
  defp email_change_result(
         {:error, %Ash.Error.Forbidden{} = error},
         socket,
         _new_email,
         current_user
       ) do
    Logger.warning(
      "Email change refused for user #{current_user.id}: " <> ErrorMessage.loggable(error)
    )

    {:noreply, email_toast(socket, :error, refusal(error))}
  end

  defp email_change_result({:error, error}, socket, _new_email, current_user) do
    Logger.error("Email change error for user #{current_user.id}: #{inspect(error)}")

    {:noreply, email_toast(socket, :error, "Failed to change email address. Please try again.")}
  end

  defp refusal(%{errors: errors} = error) do
    cond do
      text = SignInThrottled.text(error) -> text
      Enum.any?(errors, &is_struct(&1, AuthenticationFailed)) -> "Current password is incorrect"
      true -> ErrorMessage.human(error)
    end
  end

  # The confirmation sender runs in the action's after_action hook, whose
  # return value AshAuthentication ignores, so a mail it cannot send can only
  # abort the action by raising (`Email.deliver!/2`). Ash wraps that raise in
  # an `Ash.Error.Unknown` and RAISES it out of the non-bang `Ash.update/3`
  # rather than returning it; left alone it would take the whole Settings
  # LiveView down (a LiveComponent runs in its parent's process). Turn it
  # back into the error tuple the caller already handles.
  defp request_email_change(user, params, actor) do
    Ash.update(user, params, action: :change_email, actor: actor)
  rescue
    error in Ash.Error.Unknown -> {:error, error}
  end

  # Each card's notices share one toast id, so a new one replaces the last in
  # place: a toast lingers for a few seconds, and without this a quick
  # resubmit showed the earlier error ("Current password is incorrect")
  # beside the new one as if both were true. Toast only — a component's
  # flash is dropped, so the notify_* helpers' put_flash did nothing here.
  defp password_toast(socket, type, message),
    do: toast(socket, type, message, id: "security-password-notice")

  defp email_toast(socket, type, message),
    do: toast(socket, type, message, id: "security-email-notice")

  # Email is off: the sender applied the change in place of mailing a link,
  # but Ash.update/3 handed back the PRE-confirm struct, so the truth is only
  # in the database. Reload, and report what is actually stored — if the
  # auto-confirm failed (the sender logs why and still answers :ok) the
  # address did not move, and saying "changed" would be a lie.
  defp email_applied(socket, new_email) do
    current_user = socket.assigns.current_user

    case Ash.get(Alternera.Accounts.User, current_user.id, actor: current_user) do
      {:ok, reloaded} ->
        if String.downcase(to_string(reloaded.email)) == String.downcase(new_email) do
          # Keep the struct the parent already holds (its per-tab tenant
          # context is not on a fresh read) and move only what changed.
          updated = %{current_user | email: reloaded.email, confirmed_at: reloaded.confirmed_at}
          send(self(), {:user_updated, updated})

          socket
          |> assign(:current_user, updated)
          |> assign(:email_form, to_form(blank_email_form_data()))
          |> email_toast(:success, "Email address changed to #{new_email}")
        else
          Logger.error(
            "Email change for user #{current_user.id} was accepted but not applied: " <>
              "the stored address is unchanged (email is disabled; see the sender's log line)"
          )

          email_toast(socket, :error, "Failed to change email address. Please try again.")
        end

      {:error, error} ->
        Logger.error(
          "Failed to reload user #{current_user.id} after an email change: #{inspect(error)}"
        )

        email_toast(
          socket,
          :error,
          "The email change was submitted, but the page could not be refreshed. Reload to see your current address."
        )
    end
  end

  # Renders Ash errors as text for the user; never show the raw struct.
  # :change_email carries one Ash.Changeset.filter — the cooldown — so a stale
  # record here means a concurrent request won the race and the throttle
  # refused this one. Say that, rather than passing the raw error through:
  # StaleRecord's own message is "Attempted to update stale record of
  # Alternera.Accounts.User with filter: ...", which tells the reader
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
