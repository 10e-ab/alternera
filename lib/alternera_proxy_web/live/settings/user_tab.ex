defmodule AlterneraProxyWeb.Settings.UserTab do
  @moduledoc """
  The Settings page's Preferences and Assistant pages (`page`). Preferences
  holds the timezone and the layout pipelines and tests open in
  (`default_editor_layout`) under **Display**, with the theme toggle, and
  the two pauses of live updates under **Live updates**.

  A user the assistant is offered to in their current tenant
  (`AlterneraProxy.Assistant.Access.offered?/2`, `assistant_page?/1`) also
  has the **Assistant** page. It picks the user's backend (spec 059, `assistant_backend`): the
  default (nil: the tenant's, else the installation's) or one of the
  backends offered to them there (`Access.usable/2`); a stored choice that
  is not offered stays listed, marked, so a save does not silently drop it.
  New conversations start on it (`Access.for_user/2`); a conversation keeps
  the backend it started on. The card also holds the user's own switch for
  the pipeline editor's Suggest (`pipeline_suggestions`,
  `Assistant.Completion`), which the tenant's switch overrides, and the
  groups of card tools that run without a permission card for them
  (`assistant_auto_approve`, `Assistant.AutoApprove`). Only the groups the
  current tenant allows are offered; a group chosen in another tenant and
  not offered here is kept on save, since the choice is one list across
  tenants.

  Both pages save on change, as the theme does: every change writes the
  card's fields at once and shows **Saved** in its header (an error is a
  toast and is logged). The fields are `AlterneraProxyWeb.Components.SettingRow`
  rows with nothing marked changed, since nothing waits to be saved.

  Saved through the user's own `:update_assistant_preferences` action. The
  folders the coding agent works in are the installation's
  (`AlterneraProxy.Assistant.Folders`, on the installation's Assistant card),
  not a user's.
  """
  use AlterneraProxyWeb, :live_component
  require Logger
  import AlterneraProxyWeb.NotificationHelpers
  alias AlterneraProxy.Assistant.Access
  alias AlterneraProxy.Assistant.AutoApprove
  alias AlterneraProxy.Assistant.Backends
  alias AlterneraProxy.Assistant.TenantConfig

  import AlterneraProxyWeb.Components.SettingRow,
    only: [setting_row: 1, setting_check: 1, chip_group: 1]

  alias AlterneraProxyWeb.Settings.Shared.TimezoneHelpers

  @editor_layout_options [
    {"", "Not set"},
    {"horizontal", "Horizontal"},
    {"vertical", "Vertical"},
    {"parallel", "Parallel"},
    {"text", "Text"}
  ]

  @impl true
  def mount(socket) do
    {:ok, assign(socket, :initialized, false)}
  end

  @impl true
  def update(assigns, socket) do
    socket =
      socket
      |> assign(:current_user, assigns.current_user)
      |> assign(:page, Map.get(assigns, :page, "preferences"))
      |> maybe_initialize(assigns)

    {:ok, socket}
  end

  defp maybe_initialize(socket, _assigns) do
    if socket.assigns.initialized do
      socket
    else
      current_user = socket.assigns.current_user

      user_form_data = %{
        "timezone" => TimezoneHelpers.user_timezone(current_user),
        "auto_pause_on_expand" => to_string(current_user.auto_pause_on_expand || false),
        "pause_on_focus_lost" => to_string(current_user.pause_on_focus_lost != false),
        "default_editor_layout" => current_user.default_editor_layout || ""
      }

      socket
      |> assign(:initialized, true)
      |> assign(:user_form, to_form(user_form_data))
      |> assign(:timezone_options, TimezoneHelpers.get_timezone_options())
      |> assign(:editor_layout_options, @editor_layout_options)
      |> assign(:saved, nil)
      |> assign(:assistant_card?, assistant_card?(current_user))
      |> assign_assistant_form(assistant_params(current_user), %{})
    end
  end

  @doc "Whether `user` has the Assistant page: the assistant is offered to them in their current tenant."
  @spec assistant_page?(map()) :: boolean()
  def assistant_page?(user), do: Access.offered?(user, user.current_tenant_id)

  defp assistant_card?(user), do: assistant_page?(user)

  defp assistant_params(user) do
    %{
      "backend" => user.assistant_backend || "",
      "pipeline_suggestions" => to_string(user.pipeline_suggestions != false),
      "auto_approve" => Enum.map(AutoApprove.clean(user.assistant_auto_approve), &to_string/1)
    }
  end

  # The groups the current tenant lets members run without a card.
  defp auto_approve_offered(user) do
    case user.current_tenant_id do
      nil -> []
      tenant_id -> TenantConfig.get(tenant_id).auto_approve
    end
  end

  # What the chips post, plus the stored groups that are not offered here.
  defp auto_approve_value(params, user) do
    offered = auto_approve_offered(user)
    picked = Enum.filter(AutoApprove.clean(params["auto_approve"]), &(&1 in offered))
    kept = Enum.reject(AutoApprove.clean(user.assistant_auto_approve), &(&1 in offered))
    AutoApprove.clean(picked ++ kept)
  end

  # "" = the default, then the backends offered in the current tenant, plus
  # a stored choice that is not offered there.
  defp backend_options(user) do
    default = Access.for_user(%{user | assistant_backend: nil}, user.current_tenant_id)
    usable = Access.usable(user, user.current_tenant_id)

    stale =
      if user.assistant_backend in [nil | usable],
        do: [],
        else: [
          {"#{Backends.label(user.assistant_backend)} (not available)", user.assistant_backend}
        ]

    [{"Default (#{Backends.label(default)})", ""}] ++
      Enum.map(usable, &{Backends.label(&1), &1}) ++ stale
  end

  defp auto_approve_options(user) do
    offered = auto_approve_offered(user)
    for {group, label} <- AutoApprove.labels(), group in offered, do: {to_string(group), label}
  end

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  defp assign_assistant_form(socket, params, errors) do
    socket
    |> assign(:assistant_form, to_form(params, as: :assistant))
    |> assign(:assistant_errors, errors)
    |> assign(:assistant_backend_options, backend_options(socket.assigns.current_user))
    |> assign(:auto_approve_options, auto_approve_options(socket.assigns.current_user))
  end

  # The backend validation names the field.
  defp assistant_errors(%Ash.Error.Invalid{errors: errors}) do
    errors
    |> Enum.flat_map(fn
      %{field: :assistant_backend, message: message} -> [{:backend, message}]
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
        assistant_backend: blank_to_nil(params["backend"]),
        pipeline_suggestions: params["pipeline_suggestions"] == "true",
        assistant_auto_approve: auto_approve_value(params, current_user)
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
           |> assign(:saved, :assistant)}

        {:error, error} ->
          Logger.warning(
            "Assistant settings of user #{current_user.id} not saved: #{inspect(error)}"
          )

          errors = assistant_errors(error)

          socket =
            socket
            |> assign_assistant_form(params, errors)
            |> assign(:saved, nil)
            |> notify_error(
              if errors == %{},
                do: "Failed to save the assistant settings",
                else: "Assistant settings were not saved — check the marked fields"
            )

          {:noreply, socket}
      end
    else
      Logger.warning("User #{current_user.id} tried to save assistant settings without access")
      {:noreply, socket}
    end
  end

  def handle_event("save_user_settings", %{"form" => params}, socket) do
    current_user = socket.assigns.current_user

    # Update user preferences - safe because we're updating the authenticated user's own record
    # The LiveView requires authentication and we're only updating current_user
    case Ash.update(
           current_user,
           %{
             timezone: params["timezone"],
             auto_pause_on_expand: params["auto_pause_on_expand"] == "true",
             pause_on_focus_lost: params["pause_on_focus_lost"] == "true",
             default_editor_layout: blank_to_nil(params["default_editor_layout"])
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
         |> assign(:user_form, to_form(params))
         |> assign(:saved, :preferences)}

      {:error, error} ->
        Logger.error("Failed to update user preferences: #{inspect(error)}")

        {:noreply,
         socket
         |> assign(:saved, nil)
         |> notify_error("Failed to update user preferences")}
    end
  end

  attr :id, :string, required: true

  # The card header's confirmation that a change was written.
  defp saved_note(assigns) do
    ~H"""
    <span
      id={@id}
      role="status"
      class="inline-flex items-center gap-1 text-xs font-medium text-gray-600 dark:text-gray-300"
    >
      <.icon name="hero-check-circle" class="h-4 w-4 text-sky-600 dark:text-sky-400" /> Saved
    </span>
    """
  end
end
