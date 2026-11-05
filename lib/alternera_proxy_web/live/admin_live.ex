defmodule AlterneraProxyWeb.AdminLive do
  @moduledoc """
  Admin section for super administrators to manage users and tenants.

  Tab components handle their own state and events:
  - UsersTab: User search, creation, and sorting
  - TenantsTab: Tenant search, creation, and sorting
  - NotificationsTab: Installation-scoped notifications (`Notification` rows
    with a `nil` tenant_id), which belong to no tenant and so never appear on
    a tenant's own Notifications tab
  - License: `AlterneraProxyWeb.Components.LicenseCard`, the standing of the
    licence key (`AlterneraProxy.Licensing.status/0`, recomputed on every
    `handle_params/3` so a mid-run expiry shows on the next navigation) and
    the form that verifies, saves and removes one. Plain function components
    whose `license_*` events this LiveView delegates back to the card; the
    tab id `license` is what `Workers.LicenseExpiryChecker` links to
  - TrustedRootsTab: the roots upstream TLS dials trust and the certificates
    they refuse (`AlterneraProxy.SSL.TrustStore`), marked by Mozilla's list of
    removed roots, its update check and the scheduled check
  - SystemTab: installation-wide settings over `AlterneraProxy.SystemSettings`:
    the outbound email (SMTP) card, gated on `:multi_user` (which is also what
    the settings facade checks), and the assistant's card (spec 057). The tab
    is offered with `:multi_user`, or while the `:assistant` gate is on (C6;
    spec 059 dropped D5's "and a coding agent was found", since an
    installation without the CLI can still run the assistant on an API
    backend); `?admin_tab=system` without either falls back to the default tab

  `mount/3` is the authorization boundary for every tab: only a super admin on
  an installation with the `:super_admin_bypass` feature gets past it, with
  one exception (C6): a super admin without that feature is admitted to
  `?admin_tab=system` alone while the assistant's System tab is offered
  (`assistant_tab?/0`) on an installation with `:multi_user`. That page is
  `@system_only?`: no other tab is shown, every navigation lands on System,
  and the licence-card and palette events are refused. The top bar's Admin
  link does not lead there (it goes to the tenant page without the bypass),
  so the tenant page's "System settings" button is the way in, shown by
  `system_only_offered?/1`.

  Without `:multi_user` (the Free edition: one user, the super admin) the
  assistant's card is the only thing the System tab would hold for them, so
  they are not sent here at all: the tenant page's Assistant section renders
  the same card (`AlterneraProxyWeb.Admin.AssistantCard`) instead.
  """

  use AlterneraProxyWeb, :live_view
  use AlterneraProxyWeb.PaletteAction
  import AlterneraProxyWeb.NotificationHelpers
  require Logger

  alias AlterneraProxy.Assistant.Availability
  alias AlterneraProxyWeb.Admin.{TenantsTab, UsersTab}
  alias AlterneraProxyWeb.Components.LicenseCard
  alias AlterneraProxyWeb.Live.Hooks.VisibilityHook
  alias AlterneraProxyWeb.Live.Shared.AdminReturn
  alias AlterneraProxyWeb.Live.Shared.Pagination

  on_mount {AlterneraProxyWeb.LiveUserAuth, :live_user_required}

  # Memory check interval
  @memory_check_interval 30_000

  @default_tab "tenants"

  @doc """
  Whether `user` is admitted to `?admin_tab=system` alone (C6): a super admin
  on an installation with `:multi_user` but without `:super_admin_bypass`,
  while the assistant's System tab is offered. The tenant page shows its
  "System settings" link on the same rule. Without `:multi_user` the tenant
  page carries the assistant's card itself (see the moduledoc).
  """
  @spec system_only_offered?(map()) :: boolean()
  def system_only_offered?(user) do
    user.is_super_admin == true and
      AlterneraProxy.Licensing.feature_enabled?(:multi_user) and
      not AlterneraProxy.Licensing.feature_enabled?(:super_admin_bypass) and
      assistant_tab?()
  end

  @impl true
  def mount(params, _session, socket) do
    current_user = socket.assigns.current_user
    bypass? = AlterneraProxy.Licensing.feature_enabled?(:super_admin_bypass)

    system_only? = params["admin_tab"] == "system" and system_only_offered?(current_user)

    if current_user.is_super_admin and (bypass? or system_only?) do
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
        |> assign(:page_title, "Admin")
        |> assign(:active_tab, @default_tab)
        |> assign(:system_tab?, system_tab?())
        |> assign(:system_only?, system_only?)
        |> assign(:multi_user?, AlterneraProxy.Licensing.feature_enabled?(:multi_user))
        |> assign(:current_scope, :admin)
        |> assign(:current_uri, "/admin")
        |> assign(:query_string, "")
        |> assign(:timezone, current_user.timezone || "UTC")
        # User tab params
        |> assign(:user_search, "")
        |> assign(:user_sort_field, :inserted_at)
        |> assign(:user_sort_direction, :desc)
        |> assign(:user_page, 1)
        |> assign(:user_filters_collapsed, false)
        # Tenant tab params
        |> assign(:tenant_search, "")
        |> assign(:tenant_sort_field, :inserted_at)
        |> assign(:tenant_sort_direction, :desc)
        |> assign(:tenant_page, 1)
        |> assign(:tenant_filters_collapsed, false)
        |> LicenseCard.assign_license_card()

      {:ok, socket}
    else
      socket =
        socket
        |> notify_error("You must be a super admin to access this page")
        |> redirect(to: ~p"/")

      {:ok, socket}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Only process params if user is authorized (has page_title assigned)
    if socket.assigns[:page_title] do
      # Update current_uri to preserve query params
      current_uri = build_admin_uri(params)
      query_string = get_query_string(current_uri)

      # Read tab and filter params from URL
      # Re-read per navigation, like the licence status: a key saved or
      # removed on this page changes it without a remount.
      system_tab? = system_tab?()

      tab =
        params
        |> Map.get("admin_tab", socket.assigns.active_tab)
        |> permitted_tab(system_tab?)
        |> permitted_edition_tab(AlterneraProxy.Licensing.pro_edition?())
        |> system_only_tab(socket.assigns.system_only?)

      user_search = Map.get(params, "user", "")
      tenant_search = Map.get(params, "tenant", "")

      # Read sort params from URL
      user_sort_field = parse_user_sort_field(params["user_sort_by"])
      user_sort_direction = parse_sort_direction(params["user_sort_dir"])
      tenant_sort_field = parse_tenant_sort_field(params["tenant_sort_by"])
      tenant_sort_direction = parse_sort_direction(params["tenant_sort_dir"])

      # A page past the end is clamped by the tab, which knows the row count.
      user_page = Pagination.parse_page(params["user_page"])
      tenant_page = Pagination.parse_page(params["tenant_page"])

      # Read collapsed state from URL
      user_filters_collapsed = params["user_collapsed"] == "1"
      tenant_filters_collapsed = params["tenant_collapsed"] == "1"

      socket =
        socket
        |> assign(:active_tab, tab)
        |> assign(:system_tab?, system_tab?)
        |> assign(:multi_user?, AlterneraProxy.Licensing.feature_enabled?(:multi_user))
        |> assign(:current_uri, current_uri)
        |> assign(:query_string, query_string)
        |> assign(:user_search, user_search)
        |> assign(:tenant_search, tenant_search)
        |> assign(:user_sort_field, user_sort_field)
        |> assign(:user_sort_direction, user_sort_direction)
        |> assign(:tenant_sort_field, tenant_sort_field)
        |> assign(:tenant_sort_direction, tenant_sort_direction)
        |> assign(:user_page, user_page)
        |> assign(:tenant_page, tenant_page)
        |> assign(:user_filters_collapsed, user_filters_collapsed)
        |> assign(:tenant_filters_collapsed, tenant_filters_collapsed)
        |> LicenseCard.refresh_license_status()

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @palette_events ~w[switch_tab palette_create_user palette_create_tenant]

  # Admitted for the System tab only (C6): nothing else on this page acts.
  @impl true
  def handle_event(event, _params, %{assigns: %{system_only?: true}} = socket)
      when event in ["palette_create_user", "palette_create_tenant"] do
    refuse_system_only(event, socket)
  end

  def handle_event("license_" <> _ = event, _params, %{assigns: %{system_only?: true}} = socket),
    do: refuse_system_only(event, socket)

  def handle_event("palette_create_user", _params, socket) do
    if AlterneraProxy.Licensing.feature_enabled?(:multi_user) do
      send_update(AlterneraProxyWeb.Admin.UsersTab, id: "users-tab", show_create_modal: true)
    end

    {:noreply, socket}
  end

  def handle_event("palette_create_tenant", _params, socket) do
    send_update(AlterneraProxyWeb.Admin.TenantsTab, id: "tenants-tab", show_create_modal: true)
    {:noreply, socket}
  end

  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    uri = URI.parse(socket.assigns[:current_uri] || "/admin")

    existing_params =
      case uri.query do
        nil -> %{}
        query -> URI.decode_query(query)
      end

    updated_params = Map.put(existing_params, "admin_tab", tab)

    new_uri =
      if map_size(updated_params) > 0 do
        "/admin?" <> URI.encode_query(updated_params)
      else
        "/admin?admin_tab=#{tab}"
      end

    {:noreply,
     socket
     |> assign(:active_tab, tab)
     |> push_patch(to: new_uri)}
  end

  def handle_event("run_gc", _params, socket) do
    :erlang.garbage_collect(self())
    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # The licence card's form: mount/3 already admitted a super admin.
  def handle_event("license_" <> _ = event, params, socket) do
    LicenseCard.handle_event(event, params, socket)
  end

  # Handle child component messages for URL updates
  #
  # A search or a sort sends the table back to page 1, so each drops the page
  # param with it; the tab has already reloaded itself at page 1.
  @impl true
  def handle_info({:update_user_search, query}, socket) do
    {:noreply,
     patch_params(socket, %{"user" => blank_to_nil(query), "user_page" => nil}, replace: true)}
  end

  @impl true
  def handle_info({:update_user_sort, field, direction}, socket) do
    changes = %{"user_sort_by" => field, "user_sort_dir" => direction, "user_page" => nil}
    {:noreply, patch_params(socket, changes, replace: false)}
  end

  @impl true
  def handle_info({:update_user_page, page}, socket) do
    {:noreply, patch_params(socket, %{"user_page" => page_param(page)}, replace: true)}
  end

  @impl true
  def handle_info({:update_tenant_search, query}, socket) do
    {:noreply,
     patch_params(socket, %{"tenant" => blank_to_nil(query), "tenant_page" => nil}, replace: true)}
  end

  @impl true
  def handle_info({:update_tenant_page, page}, socket) do
    {:noreply, patch_params(socket, %{"tenant_page" => page_param(page)}, replace: true)}
  end

  @impl true
  def handle_info({:update_user_filters_collapsed, collapsed}, socket) do
    uri = URI.parse(socket.assigns[:current_uri] || "/admin")

    existing_params =
      case uri.query do
        nil -> %{}
        query -> URI.decode_query(query)
      end

    updated_params =
      if collapsed do
        Map.put(existing_params, "user_collapsed", "1")
      else
        Map.delete(existing_params, "user_collapsed")
      end

    new_uri =
      if map_size(updated_params) > 0 do
        "/admin?" <> URI.encode_query(updated_params)
      else
        "/admin"
      end

    {:noreply, push_patch(socket, to: new_uri, replace: true)}
  end

  @impl true
  def handle_info({:update_tenant_filters_collapsed, collapsed}, socket) do
    uri = URI.parse(socket.assigns[:current_uri] || "/admin")

    existing_params =
      case uri.query do
        nil -> %{}
        query -> URI.decode_query(query)
      end

    updated_params =
      if collapsed do
        Map.put(existing_params, "tenant_collapsed", "1")
      else
        Map.delete(existing_params, "tenant_collapsed")
      end

    new_uri =
      if map_size(updated_params) > 0 do
        "/admin?" <> URI.encode_query(updated_params)
      else
        "/admin"
      end

    {:noreply, push_patch(socket, to: new_uri, replace: true)}
  end

  @impl true
  def handle_info({:update_tenant_sort, field, direction}, socket) do
    changes = %{"tenant_sort_by" => field, "tenant_sort_dir" => direction, "tenant_page" => nil}
    {:noreply, patch_params(socket, changes, replace: false)}
  end

  # Memory monitoring - don't reschedule if tab is hidden (allows hibernation)
  def handle_info(:update_memory, socket) do
    unless socket.assigns.tab_hidden do
      Process.send_after(self(), :update_memory, @memory_check_interval)
    end

    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # Catch-all for unexpected messages - helps diagnose wake-up issues
  def handle_info(unexpected_msg, socket) do
    Logger.error(
      "[AdminLive] Received unexpected message: #{inspect(unexpected_msg, limit: 200)}"
    )

    {:noreply, socket}
  end

  # Private functions

  # Merges `changes` into the current URL's params and patches to it; a nil
  # value drops that param.
  defp patch_params(socket, changes, opts) do
    uri = URI.parse(socket.assigns[:current_uri] || "/admin")
    existing_params = if uri.query, do: URI.decode_query(uri.query), else: %{}

    updated_params =
      Enum.reduce(changes, existing_params, fn
        {key, nil}, acc -> Map.delete(acc, key)
        {key, value}, acc -> Map.put(acc, key, value)
      end)

    new_uri =
      if map_size(updated_params) > 0,
        do: "/admin?" <> URI.encode_query(updated_params),
        else: "/admin"

    push_patch(socket, to: new_uri, replace: Keyword.fetch!(opts, :replace))
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  # Page 1 is the default and stays out of the URL.
  defp page_param(page) when page > 1, do: Integer.to_string(page)
  defp page_param(_page), do: nil

  # The System tab exists with the :multi_user gate (outbound email), or
  # for the assistant's card alone (C6).
  defp system_tab?, do: AlterneraProxy.Licensing.feature_enabled?(:multi_user) or assistant_tab?()

  # The assistant's System card: its gate licensed. No CLI is needed, since
  # the card also configures the API backends (spec 059).
  defp assistant_tab?, do: Availability.licensed?()

  defp refuse_system_only(event, socket) do
    Logger.warning(
      "[AdminLive] #{event} refused for user #{socket.assigns.current_user.id}: " <>
        "admitted to the System tab only"
    )

    {:noreply, socket}
  end

  defp system_only_tab(_tab, true), do: "system"
  defp system_only_tab(tab, false), do: tab

  # A direct ?admin_tab=system without the gate lands on the default tab
  # rather than on an empty page.
  defp permitted_tab("system", false), do: @default_tab
  defp permitted_tab(tab, _system_tab?), do: tab

  # Likewise ?admin_tab=license in the Free edition, which has no key to show.
  defp permitted_edition_tab("license", false), do: @default_tab
  defp permitted_edition_tab(tab, _pro_edition?), do: tab

  defp build_admin_uri(params) do
    # This page IS the list, so landing here forgets the remembered detail page
    # — otherwise the next click on "Admin" would drag you straight back in.
    query_parts =
      params
      |> AdminReturn.clear()
      |> Enum.filter(fn
        {_key, list} when is_list(list) -> list != []
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.flat_map(fn
        {key, list} when is_list(list) ->
          Enum.map(list, fn value -> {key <> "[]", value} end)

        {key, value} ->
          [{key, value}]
      end)

    if query_parts != [] do
      "/admin?" <> URI.encode_query(query_parts)
    else
      "/admin"
    end
  end

  defp get_query_string(current_uri) when is_binary(current_uri) do
    uri = URI.parse(current_uri)
    if uri.query, do: "?" <> uri.query, else: ""
  end

  defp parse_user_sort_field(nil), do: :inserted_at
  defp parse_user_sort_field(""), do: :inserted_at

  defp parse_user_sort_field(field) when is_binary(field) do
    field_atom = String.to_existing_atom(field)

    if field_atom in UsersTab.sort_fields() do
      field_atom
    else
      :inserted_at
    end
  rescue
    ArgumentError -> :inserted_at
  end

  defp parse_tenant_sort_field(nil), do: :inserted_at
  defp parse_tenant_sort_field(""), do: :inserted_at

  defp parse_tenant_sort_field(field) when is_binary(field) do
    field_atom = String.to_existing_atom(field)

    if field_atom in TenantsTab.sort_fields() do
      field_atom
    else
      :inserted_at
    end
  rescue
    ArgumentError -> :inserted_at
  end

  defp parse_sort_direction(nil), do: :desc
  defp parse_sort_direction("asc"), do: :asc
  defp parse_sort_direction("desc"), do: :desc
  defp parse_sort_direction(_), do: :desc

  defp get_memory do
    {:memory, memory} = Process.info(self(), :memory)
    memory
  end

  defp format_memory(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_memory(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_memory(bytes), do: "#{Float.round(bytes / 1_048_576, 2)} MB"
end
