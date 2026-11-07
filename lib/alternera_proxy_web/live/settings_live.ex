defmodule AlterneraProxyWeb.SettingsLive do
  @moduledoc """
  The user's own Settings page: what belongs to the user rather than to a
  tenant. Tenant-wide settings are on the tenant's page
  (`AlterneraProxyWeb.TenantShowLive`).

  The tab ids (`settings_tab=user|security|api|certificates`) are kept
  as they were when the last two tabs were renamed, so links and
  notifications that carry them still open the same tab.

  Tab components handle their own state and events:
  - UserTab: personal preferences (timezone, auto-pause, theme), saved on change
  - SecurityTab: password and email address
  - UserApiTab ("Your API keys"): the user's own API keys
  - CertificatesTab ("Certificates to install"): the tenant CA and the
    certificates to install on the user's clients
  """
  use AlterneraProxyWeb, :live_view
  use AlterneraProxyWeb.PaletteAction
  require Logger
  require Ash.Query

  import AlterneraProxyWeb.NotificationHelpers

  alias AlterneraProxyWeb.Live.Hooks.VisibilityHook

  on_mount {AlterneraProxyWeb.LiveUserAuth, :live_user_required}

  # Memory check interval
  @memory_check_interval 30_000

  @doc "The settings tabs, in display order."
  @spec tabs() :: [%{id: String.t(), label: String.t()}]
  def tabs do
    [
      %{id: "user", label: "Personal Settings"},
      %{id: "security", label: "Security"},
      %{id: "api", label: "Your API keys"},
      %{id: "certificates", label: "Certificates to install"}
    ]
  end

  @impl true
  def mount(params, _session, socket) do
    current_user = socket.assigns[:current_user]

    # The tenant `LiveUserAuth` resolved for this tab, already loaded; the
    # read below is the fallback for a mount it left without one.
    tenant = socket.assigns[:current_tenant] || get_current_tenant(current_user)

    # Read active tab from URL params, default to "user"
    active_tab = Map.get(params, "settings_tab", "user")

    # Build current_uri from params to preserve query params from other pages
    url_params = Map.put(params, "settings_tab", active_tab)
    current_uri = build_settings_uri(url_params)

    tabs = tabs()

    # Attach visibility hook for hibernation support
    socket =
      if connected?(socket) do
        socket
        |> VisibilityHook.attach(restart_timer: {:update_memory, @memory_check_interval})
        |> then(fn s ->
          if Application.get_env(:alternera_proxy, :show_navbar_memory, false) do
            Process.send_after(self(), :update_memory, @memory_check_interval)
          end

          s
        end)
      else
        socket
        |> assign(:tab_hidden, false)
        |> assign(:woke_from_hibernation, false)
      end

    socket =
      socket
      |> assign(:memory_usage, format_memory(get_memory()))
      |> assign(:page_title, "Settings")
      |> assign(:current_scope, current_user)
      |> assign(:current_user, current_user)
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> assign(:current_tenant, tenant)
      |> assign(:tabs, tabs)
      |> assign(:active_tab, active_tab)
      |> assign(:is_super_admin, current_user.is_super_admin || false)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Check for tenant change from URL param (per-tab tenant support)
    socket = maybe_handle_tenant_change(socket, params)

    # Handle URL parameter changes from push_patch
    new_tab = Map.get(params, "settings_tab", "user")
    url_params = Map.put(params, "settings_tab", new_tab)
    current_uri = build_settings_uri(url_params)

    socket =
      socket
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)

    socket =
      if new_tab != socket.assigns.active_tab do
        socket
        |> assign(:active_tab, new_tab)
      else
        socket
      end

    {:noreply, socket}
  end

  @palette_events ~w[switch_tab]

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    # Update settings_tab parameter and push to URL
    url_params = Map.put(socket.assigns.url_params, "settings_tab", tab)
    path = build_settings_uri(url_params)

    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("run_gc", _params, socket) do
    :erlang.garbage_collect(self())
    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # Handle user update from UserTab
  @impl true
  def handle_info({:user_updated, updated_user}, socket) do
    socket =
      socket
      |> drop_carried_layouts(updated_user)
      |> assign(:current_user, updated_user)
      |> assign(:current_scope, updated_user)

    {:noreply, socket}
  end

  # Memory monitoring - don't reschedule if tab is hidden (allows hibernation)
  def handle_info(:update_memory, socket) do
    unless socket.assigns.tab_hidden do
      Process.send_after(self(), :update_memory, @memory_check_interval)
    end

    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # Handle notifications from UserApiTab component
  def handle_info({:user_api_tab_notify, {:success, message}}, socket) do
    {:noreply, notify_success(socket, message)}
  end

  def handle_info({:user_api_tab_notify, {:error, message}}, socket) do
    {:noreply, notify_error(socket, message)}
  end

  def handle_info({:user_api_tab_notify, {:warning, message}}, socket) do
    {:noreply, notify_warning(socket, message)}
  end

  def handle_info({:security_tab_notify, :password_changed}, socket) do
    {:noreply,
     socket
     |> put_flash(:info, "Password changed — sign in with your new password")
     |> redirect(to: ~p"/sign-in")}
  end

  # Catch-all for unexpected messages - helps diagnose wake-up issues
  def handle_info(unexpected_msg, socket) do
    Logger.error(
      "[SettingsLive] Received unexpected message: #{inspect(unexpected_msg, limit: 200)}"
    )

    {:noreply, socket}
  end

  # Private helper functions

  # Handle tenant change from URL parameter (per-tab tenant support)
  defp maybe_handle_tenant_change(socket, params) do
    new_tenant_id = Map.get(params, "tenant_id")
    current_tenant = socket.assigns[:current_tenant]
    current_tenant_id = if current_tenant, do: current_tenant.id, else: nil

    cond do
      is_nil(new_tenant_id) or new_tenant_id == "" ->
        socket

      new_tenant_id == current_tenant_id ->
        socket

      true ->
        user = socket.assigns.current_user

        case AlterneraProxyWeb.LiveUserAuth.resolve_tenant_from_params(params, user) do
          {:ok, tenant} ->
            Logger.info(
              "[SettingsLive] Switching tenant from #{current_tenant_id} to #{tenant.id}"
            )

            socket
            |> assign(:current_tenant, tenant)
            |> assign(
              :current_user,
              %{user | current_tenant: tenant, current_tenant_id: tenant.id}
            )

          {:error, _reason} ->
            socket
        end
    end
  end

  defp get_current_tenant(user) do
    tenant_id = user.current_tenant_id

    if tenant_id do
      case Ash.get(AlterneraProxy.Accounts.Tenant, tenant_id, actor: user) do
        {:ok, tenant} -> tenant
        _ -> create_or_get_default_tenant(user)
      end
    else
      create_or_get_default_tenant(user)
    end
  end

  defp create_or_get_default_tenant(user) do
    # Get the first tenant the user belongs to
    user_id = user.id

    query =
      AlterneraProxy.Accounts.UserTenantMembership
      |> Ash.Query.filter(user_id: user_id)
      |> Ash.Query.load([:tenant])

    case Ash.read(query, actor: user) do
      {:ok, [membership | _]} ->
        tenant = membership.tenant
        # Set as current tenant
        Ash.update(
          user,
          %{current_tenant_id: tenant.id},
          action: :set_current_tenant,
          actor: user
        )

        tenant

      _ ->
        # This shouldn't happen if migration ran correctly
        Logger.error("User #{user.id} has no tenant memberships!")
        nil
    end
  end

  # The layouts the app carries from page to page would win over a default
  # just changed, on the next pipeline or test opened.
  defp drop_carried_layouts(socket, updated_user) do
    if updated_user.default_editor_layout == socket.assigns.current_user.default_editor_layout do
      socket
    else
      url_params = Map.drop(socket.assigns.url_params, ~w(pipeline_layout test_layout))
      push_patch(socket, to: build_settings_uri(url_params))
    end
  end

  # Build current URI to preserve query params from other pages
  defp build_settings_uri(params) do
    # Keep all params as settings page doesn't use any routing params
    query_params =
      params
      |> Enum.reject(fn
        {_key, list} when is_list(list) -> list == []
        {_key, ""} -> true
        {_key, nil} -> true
        {_key, _value} -> false
      end)
      |> Map.new()

    if map_size(query_params) > 0 do
      "/settings?" <> SafeParams.encode_query(query_params)
    else
      "/settings"
    end
  end

  defp get_memory do
    {:memory, memory} = Process.info(self(), :memory)
    memory
  end

  defp format_memory(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_memory(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_memory(bytes), do: "#{Float.round(bytes / 1_048_576, 2)} MB"
end
