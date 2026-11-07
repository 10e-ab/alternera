defmodule AlterneraProxyWeb.TenantShow.UserApiTab do
  @moduledoc """
  LiveComponent for managing the current user's own API keys.

  Shows all API keys belonging to the current user (both tenant-scoped and super admin).
  Allows creating new keys with configurable tenant, role, and expiry.
  Super admin keys can only be created if current_user.is_super_admin is true.

  ## May see masked values

  The create and edit dialogs carry the `view_unmasked` checkbox of
  `AlterneraProxyWeb.Components.UnmaskedAccess` when the `:masking_access`
  gate is on AND the user may see the recorded values of the tenant the form
  has selected (`AlterneraProxy.MaskingAccess.user_permits_unmasked?/2`): a
  key cannot be granted more than its owner holds. `*_form_may_grant` is
  recomputed when the selected tenant changes, as the role list is. The
  dialogs send what was submitted; `AlterneraProxy.Accounts.ApiKey` refuses a
  grant, and the refusal is shown on the checkbox with the form left open.
  """

  use AlterneraProxyWeb, :live_component

  import AlterneraProxyWeb.Components.UnmaskedAccess,
    only: [view_unmasked_field: 1, view_unmasked_mark: 1]

  require Logger
  require Ash.Query

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Accounts.UserTenantMembership
  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxyWeb.Components.UnmaskedAccess
  alias AlterneraProxyWeb.Live.Shared.Pagination

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:all_api_keys, [])
      |> assign(:api_keys, [])
      |> assign(:api_keys_page, 1)
      |> assign(:api_keys_total_pages, 1)
      |> assign(:api_keys_total_count, 0)
      |> assign(:show_create_modal, false)
      |> assign(:create_form_error, nil)
      |> assign(:new_api_key_credentials, nil)
      |> assign(:user_memberships, [])
      |> assign(:create_form_available_roles, default_roles())
      |> assign(:create_form_selected_tenant_id, nil)
      |> assign(:create_form_selected_role, "log_viewer")
      |> assign(:create_form_selected_expires, "30")
      |> assign(:create_form_name, "")
      |> assign(:create_form_may_grant, false)
      |> assign(:create_form_view_unmasked, false)
      |> assign(:create_form_flag_errors, [])
      |> assign(:edit_api_key, nil)
      |> assign(:edit_form_error, nil)
      |> assign(:edit_form_available_roles, [])
      |> assign(:edit_form_selected_tenant_id, nil)
      |> assign(:edit_form_selected_role, nil)
      |> assign(:edit_form_may_grant, false)
      |> assign(:edit_form_view_unmasked, false)
      |> assign(:edit_form_flag_errors, [])
      |> assign(:masking_access, UnmaskedAccess.gate_on?())
      |> assign(:regenerate_api_key_id, nil)
      |> assign(:regenerate_expires_days, "30")

    {:ok, socket}
  end

  @impl true
  def update(%{current_user: current_user} = assigns, socket) do
    socket =
      socket
      |> assign(:current_user, current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:masking_access, UnmaskedAccess.gate_on?())

    # Load keys if not already loaded or if user changed
    socket =
      if socket.assigns[:all_api_keys] == [] ||
           Map.get(socket.assigns, :loaded_user_id) != current_user.id do
        socket
        |> assign(:loaded_user_id, current_user.id)
        |> load_api_keys()
        |> load_user_memberships()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("show_create_modal", _params, socket) do
    current_user = socket.assigns.current_user
    memberships = socket.assigns.user_memberships
    initial_tenant_id = initial_create_tenant_id(current_user, memberships)
    available_roles = compute_available_roles(initial_tenant_id, memberships, current_user)

    socket =
      socket
      |> assign(:show_create_modal, true)
      |> assign(:create_form_error, nil)
      |> assign(:new_api_key_credentials, nil)
      |> assign(:create_form_selected_tenant_id, initial_tenant_id)
      |> assign(:create_form_available_roles, available_roles)
      |> assign(:create_form_selected_role, first_role(available_roles))
      |> assign(:create_form_selected_expires, "30")
      |> assign(:create_form_name, "")
      |> assign(:create_form_may_grant, may_grant?(current_user, initial_tenant_id))
      |> assign(:create_form_view_unmasked, false)
      |> assign(:create_form_flag_errors, [])
      |> assign(:masking_access, UnmaskedAccess.gate_on?())

    {:noreply, socket}
  end

  def handle_event("hide_create_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_create_modal, false)
      |> assign(:create_form_error, nil)
      |> assign(:new_api_key_credentials, nil)
      |> assign(:regenerate_api_key_id, nil)
      |> assign(:regenerate_expires_days, "30")

    {:noreply, socket}
  end

  def handle_event("create_form_change", %{"create_api_key" => params}, socket) do
    selected_tenant_id = params["tenant_id"]
    current_user = socket.assigns.current_user

    selected_tenant_id =
      if selected_tenant_id == "" or is_nil(selected_tenant_id),
        do: nil,
        else: selected_tenant_id

    available_roles =
      compute_available_roles(selected_tenant_id, socket.assigns.user_memberships, current_user)

    # Keep the selected role if it's still valid, otherwise fall back to first available
    valid_role_values = Enum.map(available_roles, fn {_, v} -> v end)

    selected_role =
      if params["role"] in valid_role_values,
        do: params["role"],
        else: List.first(valid_role_values)

    # What the user may grant follows the tenant, like the role list. It is a
    # membership read, so it runs when the tenant changes, not per keystroke.
    may_grant =
      if selected_tenant_id == socket.assigns.create_form_selected_tenant_id,
        do: socket.assigns.create_form_may_grant,
        else: may_grant?(current_user, selected_tenant_id)

    socket =
      socket
      |> assign(:create_form_selected_tenant_id, selected_tenant_id)
      |> assign(:create_form_available_roles, available_roles)
      |> assign(:create_form_selected_role, selected_role)
      |> assign(:create_form_selected_expires, params["expires_in_days"] || "30")
      |> assign(:create_form_name, params["name"] || "")
      |> assign(:create_form_may_grant, may_grant)
      |> assign(
        :create_form_view_unmasked,
        submitted_flag(params, socket.assigns.create_form_view_unmasked)
      )

    {:noreply, socket}
  end

  def handle_event("create_api_key", %{"create_api_key" => params}, socket) do
    expires_in_days = String.to_integer(params["expires_in_days"] || "30")
    expires_at = DateTime.add(DateTime.utc_now(), expires_in_days, :day)
    role_str = params["role"] || "log_viewer"

    case parse_role(role_str) do
      {:ok, role} ->
        {:noreply, do_create_api_key(socket, params, role, expires_at)}

      {:error, msg} ->
        Logger.error("Invalid role in create_api_key: #{msg}")
        {:noreply, assign(socket, :create_form_error, msg)}
    end
  end

  def handle_event("delete_api_key", %{"api-key-id" => api_key_id}, socket) do
    api_key = Enum.find(socket.assigns.all_api_keys, &(&1.id == api_key_id))
    current_user = socket.assigns.current_user

    if api_key do
      case ApiKey.destroy(api_key, actor: current_user) do
        :ok ->
          socket = load_api_keys(socket)
          notify_parent({:success, "API key deleted successfully"})
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete API key #{api_key_id}: #{inspect(error)}")
          notify_parent({:error, "Failed to delete API key"})
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("api_keys_page", %{"page" => page}, socket) do
    {:noreply, paginate_api_keys(socket, Pagination.parse_page(page))}
  end

  def handle_event("edit_api_key", %{"api-key-id" => api_key_id}, socket) do
    api_key = Enum.find(socket.assigns.all_api_keys, &(&1.id == api_key_id))

    if api_key do
      available_roles =
        compute_available_roles(
          api_key.tenant_id,
          socket.assigns.user_memberships,
          socket.assigns.current_user
        )

      socket =
        socket
        |> assign(:edit_api_key, api_key)
        |> assign(:edit_form_error, nil)
        |> assign(:edit_form_selected_tenant_id, api_key.tenant_id)
        |> assign(:edit_form_available_roles, available_roles)
        |> assign(:edit_form_selected_role, to_string(api_key.role))
        |> assign(
          :edit_form_may_grant,
          may_grant?(socket.assigns.current_user, api_key.tenant_id)
        )
        |> assign(:edit_form_view_unmasked, api_key.view_unmasked == true)
        |> assign(:edit_form_flag_errors, [])
        |> assign(:masking_access, UnmaskedAccess.gate_on?())

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_event("cancel_edit_api_key", _params, socket) do
    socket =
      socket
      |> assign(:edit_api_key, nil)
      |> assign(:edit_form_error, nil)
      |> assign(:edit_form_selected_tenant_id, nil)
      |> assign(:edit_form_flag_errors, [])

    {:noreply, socket}
  end

  def handle_event("edit_form_change", %{"edit_api_key" => params}, socket) do
    # The tenant is fixed for the key's lifetime (the update action does not
    # accept it), so the role list is always computed for the key's own tenant.
    selected_tenant_id = socket.assigns.edit_api_key.tenant_id

    available_roles =
      compute_available_roles(
        selected_tenant_id,
        socket.assigns.user_memberships,
        socket.assigns.current_user
      )

    valid_role_values = Enum.map(available_roles, fn {_, v} -> v end)

    selected_role =
      if params["role"] in valid_role_values,
        do: params["role"],
        else: List.first(valid_role_values)

    socket =
      socket
      |> assign(:edit_form_selected_tenant_id, selected_tenant_id)
      |> assign(:edit_form_available_roles, available_roles)
      |> assign(:edit_form_selected_role, selected_role)
      |> assign(
        :edit_form_view_unmasked,
        submitted_flag(params, socket.assigns.edit_form_view_unmasked)
      )

    {:noreply, socket}
  end

  def handle_event("update_api_key", %{"edit_api_key" => params}, socket) do
    api_key = socket.assigns.edit_api_key
    current_user = socket.assigns.current_user
    role_str = params["role"] || to_string(api_key.role)

    case parse_role(role_str) do
      {:ok, role} ->
        {:noreply, do_update_api_key(socket, api_key, params, role, current_user)}

      {:error, msg} ->
        Logger.error("Invalid role in update_api_key: #{msg}")
        {:noreply, assign(socket, :edit_form_error, msg)}
    end
  end

  def handle_event("show_regenerate_modal", %{"api-key-id" => key_id}, socket) do
    {:noreply,
     socket |> assign(:regenerate_api_key_id, key_id) |> assign(:regenerate_expires_days, "30")}
  end

  def handle_event("cancel_regenerate", _params, socket) do
    {:noreply, assign(socket, :regenerate_api_key_id, nil)}
  end

  def handle_event("confirm_regenerate", %{"expires_in_days" => days_str}, socket) do
    key_id = socket.assigns.regenerate_api_key_id
    current_user = socket.assigns.current_user

    case Enum.find(socket.assigns.all_api_keys, &(&1.id == key_id)) do
      nil ->
        {:noreply, assign(socket, :regenerate_api_key_id, nil)}

      old_key ->
        expires_at = DateTime.add(DateTime.utc_now(), String.to_integer(days_str), :day)
        {:noreply, user_tab_perform_regenerate(old_key, expires_at, current_user, socket)}
    end
  end

  def handle_event("revoke_api_key", %{"api-key-id" => key_id}, socket) do
    current_user = socket.assigns.current_user
    api_key = Enum.find(socket.assigns.all_api_keys, &(&1.id == key_id))

    if api_key do
      case ApiKey.update(api_key, %{disabled: true}, actor: current_user) do
        {:ok, _updated} ->
          notify_parent({:success, "API key revoked"})
          {:noreply, load_api_keys(socket)}

        {:error, error} ->
          Logger.error("Failed to revoke API key #{key_id}: #{inspect(error)}")
          notify_parent({:error, "Failed to revoke API key"})
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  # Private helpers

  defp do_create_api_key(socket, params, role, expires_at) do
    current_user = socket.assigns.current_user

    tenant_id = nilify_blank(params["tenant_id"])
    default_tenant_id = nilify_blank(params["default_tenant_id"])

    create_params =
      UnmaskedAccess.put_submitted(
        %{
          name: params["name"],
          expires_at: expires_at,
          role: role,
          tenant_id: tenant_id,
          default_tenant_id: default_tenant_id
        },
        params
      )

    case ApiKey.create(create_params, actor: current_user) do
      {:ok, api_key} ->
        notify_parent(:keys_changed)

        socket
        |> assign(:new_api_key_credentials, api_key.__metadata__[:plaintext_api_key])
        |> assign(:create_form_error, nil)
        |> assign(:create_form_flag_errors, [])
        |> assign(:show_create_modal, true)
        |> load_api_keys()

      {:error, error} ->
        Logger.error("Failed to create API key for user #{current_user.id}: #{inspect(error)}")
        field_shown? = flag_field_shown?(socket, :create, error)

        socket
        |> assign(:create_form_name, params["name"] || "")
        |> assign(
          :create_form_view_unmasked,
          submitted_flag(params, socket.assigns.create_form_view_unmasked)
        )
        |> assign(:create_form_error, format_errors(error, field_shown?))
        |> assign(
          :create_form_flag_errors,
          if(field_shown?, do: UnmaskedAccess.errors(error), else: [])
        )
    end
  end

  # Whether the checkbox is on the page to carry the refusal. When it is not
  # (the event was hand-made), the dialog's error box names the flag instead.
  defp flag_field_shown?(socket, form, error) do
    may_grant =
      case form do
        :create -> socket.assigns.create_form_may_grant
        :edit -> socket.assigns.edit_form_may_grant
      end

    socket.assigns.masking_access and may_grant and UnmaskedAccess.errors(error) != []
  end

  defp submitted_flag(params, current) do
    case UnmaskedAccess.submitted(params) do
      {:ok, value} -> value
      :unchanged -> current
    end
  end

  # The checkbox is offered only for a flag the resource would accept from
  # this user: the gate is on and the user may see the tenant's recorded
  # values themselves. `AlterneraProxy.Accounts.ApiKey` decides on save.
  defp may_grant?(current_user, tenant_id) do
    UnmaskedAccess.gate_on?() and MaskingAccess.user_permits_unmasked?(current_user, tenant_id)
  end

  defp nilify_blank(val) when val == "" or is_nil(val), do: nil
  defp nilify_blank(val), do: val

  defp do_update_api_key(socket, api_key, params, role, current_user) do
    update_params =
      UnmaskedAccess.put_submitted(
        %{
          name: params["name"],
          role: role,
          default_tenant_id: nilify_blank(params["default_tenant_id"])
        },
        params
      )

    case ApiKey.update(api_key, update_params, actor: current_user) do
      {:ok, _updated} ->
        notify_parent({:success, "API key updated successfully"})

        socket
        |> assign(:edit_api_key, nil)
        |> assign(:edit_form_error, nil)
        |> assign(:edit_form_selected_tenant_id, nil)
        |> assign(:edit_form_flag_errors, [])
        |> load_api_keys()

      {:error, error} ->
        Logger.error("Failed to update API key #{api_key.id}: #{inspect(error)}")
        field_shown? = flag_field_shown?(socket, :edit, error)

        socket
        |> assign(
          :edit_form_view_unmasked,
          submitted_flag(params, socket.assigns.edit_form_view_unmasked)
        )
        |> assign(:edit_form_error, format_errors(error, field_shown?))
        |> assign(
          :edit_form_flag_errors,
          if(field_shown?, do: UnmaskedAccess.errors(error), else: [])
        )
    end
  end

  defp user_tab_perform_regenerate(old_key, expires_at, current_user, socket) do
    case ApiKey.update(old_key, %{disabled: true}, actor: current_user) do
      {:ok, _} ->
        user_tab_regenerate_create(old_key, expires_at, current_user, socket)

      {:error, error} ->
        Logger.error("Failed to disable old key before regeneration: #{inspect(error)}")
        notify_parent({:error, "Failed to regenerate API key"})
        assign(socket, :regenerate_api_key_id, nil)
    end
  end

  defp user_tab_regenerate_create(old_key, expires_at, current_user, socket) do
    case ApiKey.create(
           %{
             tenant_id: old_key.tenant_id,
             name: old_key.name,
             expires_at: expires_at,
             role: old_key.role,
             default_tenant_id: old_key.default_tenant_id,
             view_unmasked: carried_view_unmasked(old_key, current_user)
           },
           actor: current_user
         ) do
      {:ok, new_key} ->
        generated_key = new_key.__metadata__[:plaintext_api_key]

        case ApiKey.destroy(old_key, actor: current_user) do
          :ok ->
            :ok

          {:error, e} ->
            Logger.error("Failed to destroy old key during regeneration: #{inspect(e)}")
        end

        notify_parent(:keys_changed)

        socket
        |> assign(:regenerate_api_key_id, nil)
        |> assign(:new_api_key_credentials, generated_key)
        |> assign(:show_create_modal, true)
        |> load_api_keys()

      {:error, error} ->
        Logger.error("Failed to regenerate API key: #{inspect(error)}")
        user_tab_rollback_disable(old_key, current_user, socket)
    end
  end

  # The replacement carries the old key's flag when the resource would accept
  # it from this user now. When it would not (the gate went off, or the user
  # lost the permission), the key is regenerated without it rather than not
  # at all: a stored flag that nothing honours is no reason to refuse a new
  # secret.
  defp carried_view_unmasked(%{view_unmasked: true} = old_key, current_user) do
    if may_grant?(current_user, old_key.tenant_id) do
      true
    else
      Logger.warning(
        "API key #{old_key.id} regenerated without view_unmasked: " <>
          "user #{current_user.id} may not grant it for tenant #{inspect(old_key.tenant_id)}"
      )

      if UnmaskedAccess.gate_on?() do
        notify_parent(
          {:info, "The regenerated key no longer carries \"#{UnmaskedAccess.label()}\""}
        )
      end

      false
    end
  end

  defp carried_view_unmasked(_old_key, _current_user), do: false

  defp user_tab_rollback_disable(old_key, current_user, socket) do
    case ApiKey.update(old_key, %{disabled: false}, actor: current_user) do
      {:ok, _} ->
        notify_parent({:error, "Failed to regenerate API key"})

      {:error, e} ->
        Logger.error("Failed to re-enable old key after failed regeneration: #{inspect(e)}")
        notify_parent({:error, "Failed to regenerate — your old key may be disabled"})
    end

    assign(socket, :regenerate_api_key_id, nil)
  end

  # `{kind, message}` for a toast, or `:keys_changed` after a key is created
  # or regenerated (deleting and revoking toast, which tells the page too), so
  # that SettingsLive recounts the keys in its header.
  defp notify_parent(msg) do
    send(self(), {:user_api_tab_notify, msg})
  end

  defp load_api_keys(socket) do
    current_user = socket.assigns.current_user

    query =
      ApiKey
      |> Ash.Query.filter(user_id == ^current_user.id and is_nil(conversation_id))
      |> Ash.Query.load([:tenant, :default_tenant, :user])
      |> Ash.Query.sort(inserted_at: :desc)

    api_keys =
      case Ash.read(query, actor: current_user) do
        {:ok, results} ->
          results

        {:error, error} ->
          Logger.error("Error loading user API keys for #{current_user.id}: #{inspect(error)}")
          []
      end

    socket
    |> assign(:all_api_keys, api_keys)
    |> paginate_api_keys(socket.assigns.api_keys_page)
  end

  defp load_user_memberships(socket) do
    current_user = socket.assigns.current_user

    query =
      UserTenantMembership
      |> Ash.Query.filter(user_id == ^current_user.id and not disabled)
      |> Ash.Query.load([:tenant])

    memberships =
      case Ash.read(query, actor: current_user) do
        {:ok, results} ->
          results

        {:error, error} ->
          Logger.error("Error loading user memberships for #{current_user.id}: #{inspect(error)}")
          []
      end

    assign(socket, :user_memberships, memberships)
  end

  defp paginate_api_keys(socket, page) do
    Pagination.assign_page(socket, :api_keys, socket.assigns.all_api_keys, page)
  end

  # The tenant the create form opens on: the first option the select shows
  # (no tenant for a super admin, the first membership otherwise), or the
  # current tenant when the select is not rendered at all. The role list must
  # match that tenant from the start, or a Log Viewer would be offered
  # Administrator until the first change event.
  defp initial_create_tenant_id(current_user, memberships) do
    cond do
      not AlterneraProxy.Licensing.feature_enabled?(:multi_tenant) ->
        current_user.current_tenant_id

      current_user.is_super_admin ->
        nil

      true ->
        case memberships do
          [first | _] -> first.tenant_id
          [] -> nil
        end
    end
  end

  defp first_role(roles) do
    case roles do
      [{_label, value} | _] -> value
      [] -> "log_viewer"
    end
  end

  defp edit_tenant_label(api_key, memberships) do
    case Enum.find(memberships, &(&1.tenant_id == api_key.tenant_id)) do
      %{tenant: %{name: name}} -> name
      nil when is_nil(api_key.tenant_id) -> "— No tenant (Super Admin key) —"
      nil -> api_key.tenant_id
    end
  end

  # Default roles shown when no tenant is selected and user is not super admin
  defp default_roles do
    [
      {"Log Viewer", "log_viewer"},
      {"Test Admin", "test_admin"},
      {"Administrator", "tenant_admin"}
    ]
  end

  # Compute available roles based on selected tenant and the user's membership level
  defp compute_available_roles(nil, _memberships, current_user) do
    if current_user.is_super_admin and
         AlterneraProxy.Licensing.feature_enabled?(:super_admin_bypass) do
      # No tenant selected + super admin: only super admin role available
      [{"Super Admin", "super_admin"}]
    else
      # No tenant selected, non-super-admin: default tenant-scoped roles
      default_roles()
    end
  end

  defp compute_available_roles(tenant_id, memberships, _current_user) do
    # Find the user's membership role for this tenant
    membership = Enum.find(memberships, fn m -> m.tenant_id == tenant_id end)

    cond do
      membership && membership.role == :tenant_admin ->
        [
          {"Log Viewer", "log_viewer"},
          {"Test Admin", "test_admin"},
          {"Administrator", "tenant_admin"}
        ]

      membership && membership.role == :test_admin ->
        [{"Log Viewer", "log_viewer"}, {"Test Admin", "test_admin"}]

      membership ->
        [{"Log Viewer", "log_viewer"}]

      true ->
        [{"Log Viewer", "log_viewer"}]
    end
  end

  @valid_roles ~w(super_admin tenant_admin test_admin log_viewer)

  defp parse_role(role_str) when role_str in @valid_roles,
    do: {:ok, String.to_existing_atom(role_str)}

  defp parse_role(role_str), do: {:error, "Invalid role: #{role_str}"}

  defp format_errors(%Ash.Changeset{errors: errors}, _flag_field_shown?) when errors != [] do
    Enum.map_join(errors, ", ", fn error ->
      case error do
        %{field: field, message: message} -> "#{field}: #{message}"
        %{message: message} -> message
        _ -> "Unknown error"
      end
    end)
  end

  # A refusal of "May see masked values" is the one error this dialog names:
  # it is either shown on the checkbox (`nil` here when nothing else was
  # wrong) or, without the checkbox, by its label.
  defp format_errors(error, flag_field_shown?) do
    if UnmaskedAccess.errors(error) == [] do
      "Unknown error"
    else
      UnmaskedAccess.general_message(error, flag_field_shown?)
    end
  end
end
