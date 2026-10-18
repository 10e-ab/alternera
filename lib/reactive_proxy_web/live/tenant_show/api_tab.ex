defmodule ReactiveProxyWeb.TenantShow.ApiTab do
  @moduledoc """
  LiveComponent for managing API keys in tenant settings.

  Displays all tenant-scoped API keys for this tenant, as well as super admin keys
  belonging to users who are members of this tenant.

  ## May see masked values

  The Edit dialog carries the `view_unmasked` checkbox of
  `ReactiveProxyWeb.Components.UnmaskedAccess` when the `:masking_access`
  gate is on AND the user may see the recorded values of the key's tenant
  (`ReactiveProxy.MaskingAccess.user_permits_unmasked?/2`). The dialog sends
  what was submitted; `ReactiveProxy.Accounts.ApiKey` refuses a grant, and
  the refusal is shown on the checkbox with the dialog left open. This tab
  creates no keys.
  """

  use ReactiveProxyWeb, :live_component

  import ReactiveProxyWeb.Components.Clipboard, only: [clipboard: 1]

  import ReactiveProxyWeb.Components.ReactiveDetailsView

  import ReactiveProxyWeb.Components.UnmaskedAccess,
    only: [view_unmasked_field: 1, view_unmasked_mark: 1]

  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.ApiKey
  alias ReactiveProxy.Accounts.UserTenantMembership
  alias ReactiveProxy.MaskingAccess
  alias ReactiveProxyWeb.Components.UnmaskedAccess
  alias ReactiveProxyWeb.Live.Shared.Pagination

  @impl true
  def mount(socket) do
    socket =
      socket
      |> assign(:all_api_keys, [])
      |> assign(:api_keys, [])
      |> assign(:api_keys_page, 1)
      |> assign(:api_keys_total_pages, 1)
      |> assign(:api_keys_total_count, 0)
      |> assign(:edit_role_api_key_id, nil)
      |> assign(:edit_role_value, nil)
      |> assign(:edit_role_key_is_super_admin, false)
      |> assign(:edit_may_grant, false)
      |> assign(:edit_view_unmasked, false)
      |> assign(:edit_flag_errors, [])
      |> assign(:edit_form_error, nil)
      |> assign(:masking_access, UnmaskedAccess.gate_on?())
      |> assign(:regenerate_api_key_id, nil)
      |> assign(:regenerate_expires_days, "30")
      |> assign(:regenerated_key_value, nil)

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
      |> assign(:can_manage_super_admin_keys, can_manage_super_admin_keys?(current_user))

    # Load API keys if not already loaded or if tenant changed
    socket =
      if socket.assigns[:all_api_keys] == [] ||
           Map.get(socket.assigns, :tenant_id) != tenant.id do
        socket
        |> assign(:tenant_id, tenant.id)
        |> load_api_keys()
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("api_keys_page", %{"page" => page}, socket) do
    {:noreply, paginate_api_keys(socket, Pagination.parse_page(page))}
  end

  def handle_event("delete_api_key", %{"api-key-id" => api_key_id}, socket) do
    api_key = Enum.find(socket.assigns.all_api_keys, &(&1.id == api_key_id))
    current_user = socket.assigns.current_user
    tenant = socket.assigns.tenant

    if api_key do
      can_delete =
        if is_nil(api_key.tenant_id) and api_key.role == :super_admin do
          # Super admin keys can only be deleted by super admins
          can_manage_super_admin_keys?(current_user)
        else
          # Tenant-scoped keys can be deleted by any tenant admin (policy enforced by Ash)
          true
        end

      if can_delete do
        case ApiKey.destroy(api_key, actor: current_user, tenant: tenant.id) do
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
        notify_parent({:error, "Only super admins can delete super admin API keys"})
        {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("edit_api_key_role", %{"api-key-id" => api_key_id}, socket) do
    api_key = Enum.find(socket.assigns.all_api_keys, &(&1.id == api_key_id))
    current_user = socket.assigns.current_user

    can_edit =
      api_key &&
        (!is_nil(api_key.tenant_id) || can_manage_super_admin_keys?(current_user))

    if can_edit do
      socket =
        socket
        |> assign(:edit_role_api_key_id, api_key_id)
        |> assign(:edit_role_value, to_string(api_key.role))
        |> assign(:edit_role_key_is_super_admin, is_nil(api_key.tenant_id))
        |> assign(:edit_may_grant, may_grant?(current_user, api_key.tenant_id))
        |> assign(:edit_view_unmasked, api_key.view_unmasked == true)
        |> assign(:edit_flag_errors, [])
        |> assign(:edit_form_error, nil)
        |> assign(:masking_access, UnmaskedAccess.gate_on?())

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_event("cancel_edit_role", _params, socket) do
    {:noreply, close_editor(socket)}
  end

  # The dialog follows its role select: the role decides whether the
  # checkbox is the editor's to tick or implied. A disabled checkbox sends
  # nothing, and the state keeps what was ticked before the role implied it.
  def handle_event("edit_form_change", params, socket) do
    socket =
      socket
      |> assign(:edit_role_value, params["role"] || socket.assigns.edit_role_value)
      |> assign(:edit_view_unmasked, submitted_flag(params, socket.assigns.edit_view_unmasked))

    {:noreply, socket}
  end

  def handle_event("update_api_key", %{"role" => role_str} = params, socket) do
    api_key =
      Enum.find(socket.assigns.all_api_keys, &(&1.id == socket.assigns.edit_role_api_key_id))

    current_user = socket.assigns.current_user
    tenant = socket.assigns.tenant

    if api_key do
      case parse_role(role_str) do
        {:ok, role} ->
          case ApiKey.update(
                 api_key,
                 UnmaskedAccess.put_submitted(%{role: role}, params),
                 actor: current_user,
                 tenant: tenant.id
               ) do
            {:ok, _updated} ->
              socket =
                socket
                |> close_editor()
                |> load_api_keys()

              notify_parent({:success, "API key updated successfully"})
              {:noreply, socket}

            {:error, error} ->
              Logger.error("Failed to update API key #{api_key.id}: #{inspect(error)}")
              {:noreply, show_update_refusal(socket, error, params)}
          end

        {:error, msg} ->
          Logger.error("Invalid role in update_api_key: #{msg}")
          notify_parent({:error, "Failed to update API key"})
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("show_regenerate_modal", %{"api-key-id" => api_key_id}, socket) do
    {:noreply,
     socket
     |> assign(:regenerate_api_key_id, api_key_id)
     |> assign(:regenerate_expires_days, "30")}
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
        {:noreply, perform_regenerate(old_key, expires_at, current_user, socket)}
    end
  end

  def handle_event("close_regenerated_key", _params, socket) do
    {:noreply, assign(socket, :regenerated_key_value, nil)}
  end

  def handle_event("revoke_api_key", %{"api-key-id" => api_key_id}, socket) do
    current_user = socket.assigns.current_user
    tenant = socket.assigns.tenant
    api_key = Enum.find(socket.assigns.all_api_keys, &(&1.id == api_key_id))

    if api_key do
      case ApiKey.update(api_key, %{disabled: true}, actor: current_user, tenant: tenant.id) do
        {:ok, _updated} ->
          notify_parent({:success, "API key revoked"})
          {:noreply, load_api_keys(socket)}

        {:error, error} ->
          Logger.error("Failed to revoke API key #{api_key_id}: #{inspect(error)}")
          notify_parent({:error, "Failed to revoke API key"})
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  # Private helpers

  defp close_editor(socket) do
    socket
    |> assign(:edit_role_api_key_id, nil)
    |> assign(:edit_role_value, nil)
    |> assign(:edit_role_key_is_super_admin, false)
    |> assign(:edit_flag_errors, [])
    |> assign(:edit_form_error, nil)
  end

  # The dialog stays open on what was submitted. A refusal of the flag is
  # shown on the checkbox; without the checkbox on the page (the event was
  # hand-made) the dialog's error box names it. Any other failure keeps the
  # toast it always had.
  defp show_update_refusal(socket, error, params) do
    flag_errors = UnmaskedAccess.errors(error)

    field_shown? =
      socket.assigns.masking_access and socket.assigns.edit_may_grant and flag_errors != []

    form_error =
      if flag_errors == [] do
        notify_parent({:error, "Failed to update API key"})
        nil
      else
        UnmaskedAccess.general_message(error, field_shown?)
      end

    socket
    |> assign(:edit_role_value, params["role"])
    |> assign(:edit_view_unmasked, submitted_flag(params, socket.assigns.edit_view_unmasked))
    |> assign(:edit_flag_errors, if(field_shown?, do: flag_errors, else: []))
    |> assign(:edit_form_error, form_error)
  end

  defp submitted_flag(params, current) do
    case UnmaskedAccess.submitted(params) do
      {:ok, value} -> value
      :unchanged -> current
    end
  end

  # The checkbox is offered only for a flag the resource would accept from
  # this user: the gate is on and the user may see the tenant's recorded
  # values themselves. `ReactiveProxy.Accounts.ApiKey` decides on save.
  defp may_grant?(current_user, tenant_id) do
    UnmaskedAccess.gate_on?() and MaskingAccess.user_permits_unmasked?(current_user, tenant_id)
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

  # Tenant-less super-admin keys can only be changed or deleted by a super
  # admin whose bypass is licensed; the buttons follow the same rule.
  defp can_manage_super_admin_keys?(current_user) do
    current_user.is_super_admin == true and
      ReactiveProxy.Licensing.feature_enabled?(:super_admin_bypass)
  end

  defp perform_regenerate(old_key, expires_at, current_user, socket) do
    case ApiKey.update(old_key, %{disabled: true}, actor: current_user) do
      {:ok, _} ->
        regenerate_create(old_key, expires_at, current_user, socket)

      {:error, error} ->
        Logger.error("Failed to disable old key before regeneration: #{inspect(error)}")
        notify_parent({:error, "Failed to regenerate API key"})
        assign(socket, :regenerate_api_key_id, nil)
    end
  end

  # The replacement carries everything the row showed for the old key. A
  # super-admin key's default tenant is the tenant the MCP server starts in,
  # so dropping it here would silently change what that key does.
  defp regenerate_create(old_key, expires_at, current_user, socket) do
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

        socket
        |> assign(:regenerate_api_key_id, nil)
        |> assign(:regenerated_key_value, generated_key)
        |> load_api_keys()

      {:error, error} ->
        Logger.error("Failed to regenerate API key: #{inspect(error)}")
        rollback_disable(old_key, current_user, socket)
    end
  end

  defp rollback_disable(old_key, current_user, socket) do
    case ApiKey.update(old_key, %{disabled: false}, actor: current_user) do
      {:ok, _} ->
        notify_parent({:error, "Failed to regenerate API key"})

      {:error, e} ->
        Logger.error("Failed to re-enable old key after failed regeneration: #{inspect(e)}")
        notify_parent({:error, "Failed to regenerate — your old key may be disabled"})
    end

    assign(socket, :regenerate_api_key_id, nil)
  end

  @valid_roles ~w(super_admin tenant_admin test_admin log_viewer)

  defp parse_role(role_str) when role_str in @valid_roles,
    do: {:ok, String.to_existing_atom(role_str)}

  defp parse_role(role_str), do: {:error, "Invalid role: #{role_str}"}

  defp notify_parent(msg) do
    send(self(), {:api_tab_notify, msg})
  end

  defp load_api_keys(socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    # Load tenant-scoped keys for this tenant
    tenant_scoped_keys =
      ApiKey
      |> Ash.Query.filter(tenant_id == ^tenant.id and is_nil(conversation_id))
      |> Ash.Query.load([:user, :tenant, :default_tenant])
      |> Ash.Query.sort(inserted_at: :desc)
      |> then(fn query ->
        case Ash.read(query, actor: current_user, tenant: tenant.id) do
          {:ok, results} ->
            results

          {:error, error} ->
            Logger.error("Error loading tenant API keys: #{inspect(error)}")
            []
        end
      end)

    # Super admin keys are only visible to super admins — non-super-admins always get []
    # due to Ash policies, so skip the query entirely for them.
    super_admin_keys =
      if current_user.is_super_admin and
           ReactiveProxy.Licensing.feature_enabled?(:super_admin_bypass) do
        load_super_admin_keys_for_tenant(tenant, current_user)
      else
        []
      end

    # Combine and sort by inserted_at desc
    api_keys =
      (tenant_scoped_keys ++ super_admin_keys)
      |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})

    socket
    |> assign(:all_api_keys, api_keys)
    |> paginate_api_keys(socket.assigns.api_keys_page)
  end

  defp load_super_admin_keys_for_tenant(tenant, current_user) do
    # First, get user_ids of all members of this tenant
    membership_query =
      UserTenantMembership
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.select([:user_id])

    member_user_ids =
      case Ash.read(membership_query, actor: current_user) do
        {:ok, memberships} ->
          Enum.map(memberships, & &1.user_id)

        {:error, error} ->
          Logger.error(
            "Error loading tenant memberships for super admin key lookup: #{inspect(error)}"
          )

          []
      end

    if member_user_ids == [] do
      []
    else
      # Load super admin keys for those users
      super_admin_query =
        ApiKey
        |> Ash.Query.filter(
          is_nil(tenant_id) and role == :super_admin and user_id in ^member_user_ids and
            is_nil(conversation_id)
        )
        |> Ash.Query.load([:user, :tenant, :default_tenant])
        |> Ash.Query.sort(inserted_at: :desc)

      case Ash.read(super_admin_query, actor: current_user) do
        {:ok, results} ->
          results

        {:error, error} ->
          Logger.error("Error loading super admin API keys for tenant: #{inspect(error)}")
          []
      end
    end
  end

  defp paginate_api_keys(socket, page) do
    Pagination.assign_page(socket, :api_keys, socket.assigns.all_api_keys, page)
  end
end
