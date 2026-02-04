defmodule ReactiveProxyWeb.Settings.UserTab do
  @moduledoc """
  User personal preferences tab for Settings.
  Handles timezone selection, auto-pause preference, and theme toggle.
  """
  use ReactiveProxyWeb, :live_component
  require Logger
  import ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxyWeb.Settings.Shared.TimezoneHelpers

  @impl true
  def mount(socket) do
    {:ok, assign(socket, :initialized, false)}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:current_user, assigns.current_user)
      |> maybe_initialize(assigns)

    {:ok, socket}
  end

  defp maybe_initialize(socket, _assigns) do
    if socket.assigns.initialized do
      socket
    else
      current_user = socket.assigns.current_user

      user_form_data = %{
        "timezone" => current_user.timezone || "UTC",
        "auto_pause_on_expand" => current_user.auto_pause_on_expand || false,
        "pause_on_focus_lost" => current_user.pause_on_focus_lost != false
      }

      socket
      |> assign(:initialized, true)
      |> assign(:user_form, to_form(user_form_data))
      |> assign(:timezone_options, TimezoneHelpers.get_timezone_options())
      |> assign(:saved, false)
    end
  end

  @impl true
  def handle_event("save_user_settings", params, socket) do
    current_user = socket.assigns.current_user

    # Update user preferences - safe because we're updating the authenticated user's own record
    # The LiveView requires authentication and we're only updating current_user
    case Ash.update(
           current_user,
           %{
             timezone: params["timezone"],
             auto_pause_on_expand: params["auto_pause_on_expand"] == "true",
             pause_on_focus_lost: params["pause_on_focus_lost"] == "true"
           },
           action: :update_preferences,
           actor: current_user
         ) do
      {:ok, updated_user} ->
        # Notify parent to update current_user/current_scope
        send(self(), {:user_updated, updated_user})

        {:noreply,
         socket
         |> assign(:current_user, updated_user)
         |> notify_success("User preferences updated successfully")
         |> assign(:saved, true)}

      {:error, error} ->
        Logger.error("Failed to update user preferences: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to update user preferences")}
    end
  end
end
