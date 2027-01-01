defmodule AlterneraWeb.SettingsLive do
  @moduledoc """
  The user's own Settings page: what belongs to the user rather than to a
  tenant, and follows them across tenants. Tenant-wide settings are on the
  tenant's page (`AlterneraWeb.TenantShowLive`), installation-wide ones
  on Admin (`AlterneraWeb.AdminLive`).

  A grouped side navigation (`AlterneraWeb.Components.SideNav`, a select
  on phones) picks the page, kept in `?settings_tab=`. `pages/0` lists them:

    * **You:** Preferences (`UserTab`, page `preferences`: time zone, editor
      layout, theme and the two live-update pauses, saved on change) and
      Assistant (`UserTab`, page `assistant`: the user's backend and
      Suggest, saved on change; shown while the assistant is offered to the
      user in their current tenant, `UserTab.assistant_page?/1`)
    * **Sign-in:** Email address (`SecurityTab`, page `email`; shown with
      `:multi_user`, as the `:change_email` action is gated), Password
      (`SecurityTab`, page `password`) and Your API keys (`UserApiTab`)
    * **Your machines:** Certificates to install (`CertificatesTab`)

  The header's stat line shows the user's email, how many API keys they
  have and how many tenants they belong to, each a way to its page.

  ## Old links

  The ids of the old tab bar still open where their content now is
  (`legacy_page/1`): `user` opens Preferences and `security` opens Password.
  `api` and `certificates` are still the ids of their pages. A page that
  does not show, or an unknown id, opens Preferences. Every resolved id
  replaces the URL's, so the address bar names the page shown.
  """
  use AlterneraWeb, :live_view
  use AlterneraWeb.PaletteAction
  require Logger
  require Ash.Query

  import AlterneraWeb.NotificationHelpers

  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]
  import AlterneraWeb.Components.StatLine, only: [stat_line: 1]

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.TenantRole
  alias Alternera.Policies.SuperAdminCheck
  alias Alternera.Proxy.SignInCopy
  alias AlterneraWeb.Live.Hooks.VisibilityHook
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers
  alias AlterneraWeb.Settings.UserTab

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  # Memory check interval
  @memory_check_interval 30_000

  @default_page "preferences"

  # {id, label, group}, in the side navigation's order.
  @pages [
    {"preferences", "Preferences", "You"},
    {"assistant", "Assistant", "You"},
    {"email", "Email address", "Sign-in"},
    {"password", "Password", "Sign-in"},
    {"api", "Your API keys", "Sign-in"},
    {"certificates", "Certificates to install", "Your machines"}
  ]

  # The old tab bar's ids that are not page ids any more.
  @legacy_pages %{"user" => "preferences", "security" => "password"}

  @doc "The pages as `{id, label, group}`, in the side navigation's order."
  @spec pages() :: [{String.t(), String.t(), String.t()}]
  def pages, do: @pages

  @doc "The page an old tab id opens: `user` is Preferences, `security` Password."
  @spec legacy_page(String.t()) :: String.t()
  def legacy_page(id), do: Map.get(@legacy_pages, id, id)

  @impl true
  def mount(params, _session, socket) do
    current_user = socket.assigns[:current_user]

    # The tenant `LiveUserAuth` resolved for this tab, already loaded; the
    # read below is the fallback for a mount it left without one.
    tenant = socket.assigns[:current_tenant] || get_current_tenant(current_user)

    shown = shown_pages(current_user)
    active_tab = resolve_page(params["settings_tab"], shown)

    # Build current_uri from params to preserve query params from other pages
    url_params = Map.put(params, "settings_tab", active_tab)
    current_uri = build_settings_uri(url_params)

    # Attach visibility hook for hibernation support
    socket =
      if connected?(socket) do
        socket
        |> VisibilityHook.attach(restart_timer: {:update_memory, @memory_check_interval})
        |> then(fn s ->
          if Application.get_env(:alternera, :show_navbar_memory, false) do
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
      |> assign(:shown_pages, shown)
      |> assign(:active_tab, active_tab)
      |> assign(:is_super_admin, current_user.is_super_admin || false)
      |> assign_header_counts()

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Check for tenant change from URL param (per-tab tenant support)
    socket = maybe_handle_tenant_change(socket, params)

    # Which pages show follows the tenant (the assistant is offered per
    # tenant), so it is read again per navigation.
    shown = shown_pages(socket.assigns.current_user)
    new_tab = resolve_page(params["settings_tab"], shown)
    url_params = Map.put(params, "settings_tab", new_tab)
    current_uri = build_settings_uri(url_params)

    socket =
      socket
      |> assign(:shown_pages, shown)
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)

    socket =
      if new_tab != socket.assigns.active_tab do
        socket
        |> assign(:active_tab, new_tab)
        |> assign_header_counts()
      else
        socket
      end

    # An old id (`user`, `security`), a hidden page or an unknown one opened
    # another page: the URL names the page shown.
    socket =
      if params["settings_tab"] && params["settings_tab"] != new_tab,
        do: push_patch(socket, to: current_uri, replace: true),
        else: socket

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
  # A key created, regenerated or deleted changes the header's count.
  def handle_info({:user_api_tab_notify, {:success, message}}, socket) do
    {:noreply, socket |> assign_header_counts() |> notify_success(message)}
  end

  def handle_info({:user_api_tab_notify, :keys_changed}, socket) do
    {:noreply, assign_header_counts(socket)}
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

  # The ids of the pages this user has, in order.
  defp shown_pages(user) do
    shown? = fn
      "assistant" -> UserTab.assistant_page?(user)
      "email" -> Alternera.Licensing.feature_enabled?(:multi_user)
      _always -> true
    end

    for {id, _label, _group} <- @pages, shown?.(id), do: id
  end

  defp resolve_page(nil, _shown), do: @default_page

  defp resolve_page(id, shown) do
    page = legacy_page(id)
    if page in shown, do: page, else: @default_page
  end

  # The stat line's counts: the user's API keys and the tenants they belong
  # to. Read on mount and on every page change, and after a key changes.
  defp assign_header_counts(socket) do
    user = socket.assigns.current_user
    tenant = socket.assigns[:current_tenant]

    socket
    # What was counted stays while the database is away: a count that fails
    # would keep the page from going to another section.
    |> assign(
      :api_key_count,
      if(SignInCopy.away?(), do: socket.assigns[:api_key_count], else: api_key_count(user))
    )
    |> assign(:tenant_count, tenant_count(socket.assigns[:user_tenants]))
    |> assign(
      :tenant_page_id,
      if(tenant && tenant_admin?(user, tenant.id, socket.assigns[:mount_memberships]),
        do: tenant.id
      )
    )
  end

  # The keys of the Your API keys list: the user's own, not a conversation's.
  defp api_key_count(user) do
    query = Ash.Query.filter(ApiKey, user_id == ^user.id and is_nil(conversation_id))

    case Ash.count(query, actor: user) do
      {:ok, count} ->
        count

      {:error, error} ->
        Logger.warning("[SettingsLive] could not count API keys of #{user.id}: #{inspect(error)}")
        nil
    end
  end

  defp tenant_count(tenants) when is_list(tenants), do: length(tenants)
  defp tenant_count(_not_loaded), do: nil

  # The tenants count links to the current tenant's page for someone who
  # may open it.
  defp tenant_admin?(user, tenant_id, memberships) do
    SuperAdminCheck.user?(user) or
      TenantRole.tenant_admin?(user, tenant_id, memberships)
  end

  defp count_label(1, singular, _plural), do: "1 " <> singular
  defp count_label(count, _singular, plural), do: "#{count} " <> plural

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

        case AlterneraWeb.LiveUserAuth.resolve_tenant_from_params(params, user) do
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
      case Ash.get(Alternera.Accounts.Tenant, tenant_id, actor: user) do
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
      Alternera.Accounts.UserTenantMembership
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
