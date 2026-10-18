defmodule ReactiveProxyWeb.Settings.UserTab do
  @moduledoc """
  User personal preferences tab for Settings.
  Handles timezone selection, auto-pause preference, and theme toggle.

  A super admin also gets the **Assistant** card while the assistant is
  available (`ReactiveProxy.Assistant.Availability.enabled?/0`, spec 057 D3):
  the folder the assistant works in and extra folders it may read and, with
  the user's approval, edit. Saved through the user's own
  `:update_assistant_preferences` action, which checks each folder on the
  proxy's machine; a refused folder is shown under its field.
  """
  use ReactiveProxyWeb, :live_component
  require Logger
  import ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxy.Assistant.Availability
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
      |> assign(:assistant_card?, assistant_card?(current_user))
      |> assign_assistant_form(assistant_params(current_user), %{})
    end
  end

  # Super admins only (D4), and only while the assistant is offered.
  defp assistant_card?(%{is_super_admin: true}), do: Availability.enabled?()
  defp assistant_card?(_user), do: false

  defp assistant_params(user) do
    %{
      "working_dir" => user.assistant_working_dir || "",
      "extra_dirs" => Enum.join(user.assistant_extra_dirs || [], "\n")
    }
  end

  defp assign_assistant_form(socket, params, errors) do
    socket
    |> assign(:assistant_form, to_form(params, as: :assistant))
    |> assign(:assistant_errors, errors)
  end

  defp split_lines(value) when is_binary(value) do
    value
    |> String.split(["\r\n", "\n"])
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp split_lines(_value), do: []

  # The folder validation names the field; several messages for the extra
  # folders are joined.
  defp assistant_errors(%Ash.Error.Invalid{errors: errors}) do
    errors
    |> Enum.flat_map(fn
      %{field: :assistant_working_dir, message: message} -> [{:working_dir, message}]
      %{field: :assistant_extra_dirs, message: message} -> [{:extra_dirs, message}]
      _ -> []
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {field, messages} -> {field, Enum.join(messages, "; ")} end)
  end

  defp assistant_errors(_error), do: %{}

  @impl true
  def handle_event("save_assistant_settings", %{"assistant" => params}, socket) do
    current_user = socket.assigns.current_user

    if assistant_card?(current_user) do
      attrs = %{
        assistant_working_dir: params["working_dir"],
        assistant_extra_dirs: split_lines(params["extra_dirs"])
      }

      case Ash.update(current_user, attrs,
             action: :update_assistant_preferences,
             actor: current_user
           ) do
        {:ok, updated_user} ->
          send(self(), {:user_updated, updated_user})

          {:noreply,
           socket
           |> assign(:current_user, updated_user)
           |> assign_assistant_form(assistant_params(updated_user), %{})
           |> notify_success("Assistant folders saved")}

        {:error, error} ->
          Logger.warning(
            "Assistant folders of user #{current_user.id} not saved: #{inspect(error)}"
          )

          errors = assistant_errors(error)

          socket =
            socket
            |> assign_assistant_form(params, errors)
            |> notify_error(
              if errors == %{},
                do: "Failed to save the assistant folders",
                else: "Assistant folders were not saved — check the marked fields"
            )

          {:noreply, socket}
      end
    else
      Logger.warning("User #{current_user.id} tried to save assistant folders without access")
      {:noreply, socket}
    end
  end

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
