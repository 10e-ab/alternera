defmodule ReactiveProxyWeb.Settings.SecurityTab do
  @moduledoc """
  Security settings tab for Settings.
  Handles password change and SSL certificate download.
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
    end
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
            # Clear the password form
            password_form_data = %{
              "current_password" => "",
              "password" => "",
              "password_confirmation" => ""
            }

            {:noreply,
             socket
             |> notify_success("Password changed successfully")
             |> assign(:password_form, to_form(password_form_data))}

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
end
