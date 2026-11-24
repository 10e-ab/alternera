defmodule AlterneraProxyWeb.AdminLive do
  @moduledoc """
  The installation's Admin page, for super administrators: what belongs to
  the whole installation rather than to one tenant (each tenant has its own
  page, `AlterneraProxyWeb.TenantShowLive`).

  A grouped side navigation (`AlterneraProxyWeb.Components.SideNav`, a select
  on phones) picks the page, kept in `?admin_tab=`. `pages/0` lists them in
  order with their group:

    * **People:** Tenants (`TenantsTab`), Users (`UsersTab`)
    * **Security:** Trusted roots (`TrustedRootsTab`: the roots upstream TLS
      dials trust and the certificates they refuse,
      `AlterneraProxy.SSL.TrustStore`), Allowed addresses
      (`AllowedAddressesPage`: the hosts the SSRF guard lets through)
    * **Services:** Email (`EmailPage`, the outbound SMTP relay) and
      Assistant (`AlterneraProxyWeb.Admin.AssistantCard`)
    * **Installation:** Notifications (`NotificationsTab`: `Notification`
      rows with a `nil` tenant_id, which belong to no tenant and so never
      appear on a tenant's own Notifications page; the side navigation counts
      the pending ones), Resource packages
      (`ResourcePackagesTab`: resource packages that left the build with
      their data still in the database, `AlterneraProxy.Resources.Orphans`)
      and License
      (`AlterneraProxyWeb.Components.LicenseCard`, the standing of the
      licence key, `AlterneraProxy.Licensing.status/0`, recomputed on every
      `handle_params/3` so a mid-run expiry shows on the next navigation; its
      `license_*` events this LiveView delegates back to the card; the page id
      `license` is what `Workers.LicenseExpiryChecker` links to)

  The header's stat line counts tenants, users and pending installation
  notifications and names the licence state, each a way to its page.

  ## Gating

  License exists in the Pro edition only. Email and Allowed addresses need
  `:multi_user` (which is also what the settings facade checks before
  writing), the Assistant its gate (`assistant_page?/0`; spec 059 dropped D5's
  "and a coding agent was found", since an installation without the CLI can
  still run the assistant on an API backend). Those three are the System
  pages (`system_pages/0`), the old System tab split in three; `@system_tab?`
  is whether any of them shows. A page id that does not show, or one this
  page does not know, lands on the first page that does.

  ## Old links

  `?admin_tab=system`, the old System tab's id, opens the first System page
  the installation shows (Email, else Allowed addresses, else Assistant).
  Every resolved id replaces the URL's, so the address bar names the page
  shown.

  ## Authorization

  `mount/3` is the authorization boundary for every page: only a super admin
  on an installation with the `:super_admin_bypass` feature gets past it,
  with one exception (C6): a super admin without that feature is admitted to
  the System pages alone (`?admin_tab=system` or one of their own ids) while
  the Assistant page is offered (`assistant_page?/0`) on an installation with
  `:multi_user`. That visit is `@system_only?`: no other page shows, every
  navigation lands on a System page, and the licence-card and palette events
  are refused. The top bar's Admin link does not lead there (it goes to the
  tenant page without the bypass), so the tenant page's "System settings"
  entry is the way in, shown by `system_only_offered?/1`.

  Without `:multi_user` (the Free edition: one user, the super admin) the
  assistant's card is the only System page they would have, so they are not
  sent here at all: the tenant page's Assistant section renders the same card
  instead.

  ## Unsaved changes

  Email, Allowed addresses and Assistant edit in place with a save bar
  (`AlterneraProxyWeb.Components.SaveBar`). Each reports its count of unsaved
  changes with `{:admin_page_dirty, count}`; picking another entry in the side
  navigation while it is above zero asks first in that bar (`@leave_to`), and
  **Discard and leave** goes on.
  """

  use AlterneraProxyWeb, :live_view
  use AlterneraProxyWeb.PaletteAction
  import AlterneraProxyWeb.NotificationHelpers
  import AlterneraProxyWeb.Components.SideNav, only: [side_nav: 1]
  import AlterneraProxyWeb.Components.StatLine, only: [stat_line: 1]
  require Logger

  alias AlterneraProxy.Accounts.{Tenant, User}
  alias AlterneraProxy.Assistant.Availability
  alias AlterneraProxyWeb.Admin.{TenantsTab, UsersTab}
  alias AlterneraProxyWeb.Components.LicenseCard
  alias AlterneraProxyWeb.Live.Hooks.VisibilityHook
  alias AlterneraProxyWeb.Live.Shared.AdminReturn
  alias AlterneraProxyWeb.Live.Shared.Pagination
  alias AlterneraProxyWeb.Settings.Shared.TimezoneHelpers

  on_mount {AlterneraProxyWeb.LiveUserAuth, :live_user_required}

  # Memory check interval
  @memory_check_interval 30_000

  @default_tab "tenants"

  # {id, label, group}, in the side navigation's order.
  @pages [
    {"tenants", "Tenants", "People"},
    {"users", "Users", "People"},
    {"trusted_roots", "Trusted roots", "Security"},
    {"allowed_addresses", "Allowed addresses", "Security"},
    {"email", "Email", "Services"},
    {"assistant", "Assistant", "Services"},
    {"notifications", "Notifications", "Installation"},
    {"resource_packages", "Resource packages", "Installation"},
    {"license", "License", "Installation"}
  ]

  @page_labels Map.new(@pages, fn {id, label, _group} -> {id, label} end)

  # The old System tab's three cards, each a page of its own now.
  @system_pages ~w(email allowed_addresses assistant)

  @doc "The pages as `{id, label, group}`, in the side navigation's order."
  @spec pages() :: [{String.t(), String.t(), String.t()}]
  def pages, do: @pages

  @doc "The pages the old System tab held; `?admin_tab=system` opens the first one shown."
  @spec system_pages() :: [String.t()]
  def system_pages, do: @system_pages

  @doc """
  Whether `user` is admitted to the System pages alone (C6): a super admin
  on an installation with `:multi_user` but without `:super_admin_bypass`,
  while the Assistant page is offered. The tenant page shows its
  "System settings" link on the same rule. Without `:multi_user` the tenant
  page carries the assistant's card itself (see the moduledoc).
  """
  @spec system_only_offered?(map()) :: boolean()
  def system_only_offered?(user) do
    user.is_super_admin == true and
      AlterneraProxy.Licensing.feature_enabled?(:multi_user) and
      not AlterneraProxy.Licensing.feature_enabled?(:super_admin_bypass) and
      assistant_page?()
  end

  @impl true
  def mount(params, _session, socket) do
    current_user = socket.assigns.current_user
    bypass? = AlterneraProxy.Licensing.feature_enabled?(:super_admin_bypass)

    system_only? =
      params["admin_tab"] in ["system" | @system_pages] and
        system_only_offered?(current_user)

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
        |> assign(:active_tab, nil)
        |> assign(:system_only?, system_only?)
        |> assign_shown_pages()
        |> assign(:page_dirty, 0)
        |> assign(:pending_tab, nil)
        |> assign(:leave_to, nil)
        |> assign_counts()
        |> assign(:current_scope, :admin)
        |> assign(:current_uri, "/admin")
        |> assign(:query_string, "")
        |> assign(:timezone, TimezoneHelpers.user_timezone(current_user))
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

      # Which pages show is re-read per navigation, like the licence status:
      # a key saved or removed on this page changes it without a remount.
      socket = assign_shown_pages(socket)
      requested = params["admin_tab"] || socket.assigns.active_tab || @default_tab
      tab = resolve_tab(requested, socket.assigns.shown_pages)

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

      previous_tab = socket.assigns.active_tab

      socket =
        socket
        |> assign(:active_tab, tab)
        |> forget_dirty_on_page_change(previous_tab)
        |> refresh_counts(previous_tab)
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

      # An old id (`system`), a hidden page or an unknown one opened another
      # page: the URL names the page shown.
      socket =
        if params["admin_tab"] && params["admin_tab"] != tab,
          do: patch_params(socket, %{"admin_tab" => tab}, replace: true),
          else: socket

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

  # Leaving a settings page with unsaved changes asks first, in the page's
  # own save bar (`leave_to`); its two buttons answer below.
  def handle_event("switch_tab", %{"tab" => tab}, socket)
      when tab != socket.assigns.active_tab and socket.assigns.page_dirty > 0 do
    {:noreply,
     socket
     |> assign(:pending_tab, tab)
     |> assign(:leave_to, Map.get(@page_labels, tab, "another page"))}
  end

  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    patch_to_tab(socket, tab)
  end

  def handle_event("keep_editing", _params, socket) do
    {:noreply, clear_pending_tab(socket)}
  end

  def handle_event("discard_and_leave", _params, socket) do
    case socket.assigns.pending_tab do
      nil ->
        {:noreply, socket}

      tab ->
        socket
        |> assign(:page_dirty, 0)
        |> clear_pending_tab()
        |> patch_to_tab(tab)
    end
  end

  def handle_event("run_gc", _params, socket) do
    :erlang.garbage_collect(self())
    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # The licence card's form: mount/3 already admitted a super admin. A key
  # installed or removed here changes which pages show.
  def handle_event("license_" <> _ = event, params, socket) do
    with {:noreply, socket} <- LicenseCard.handle_event(event, params, socket) do
      {:noreply, assign_shown_pages(socket)}
    end
  end

  defp patch_to_tab(socket, tab) do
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

    {:noreply, push_patch(socket, to: new_uri)}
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

  # The open settings page's count of unsaved changes: picking another entry
  # asks first while it is above zero.
  def handle_info({:admin_page_dirty, count}, socket) when is_integer(count) do
    socket = assign(socket, :page_dirty, count)
    {:noreply, if(count == 0, do: clear_pending_tab(socket), else: socket)}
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

  # "1 tenant", "12 tenants"; nil when the count could not be read.
  defp count_label(nil, _singular, _plural), do: nil
  defp count_label(1, singular, _plural), do: "1 " <> singular
  defp count_label(count, _singular, plural), do: "#{count} " <> plural

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  # Page 1 is the default and stays out of the URL.
  defp page_param(page) when page > 1, do: Integer.to_string(page)
  defp page_param(_page), do: nil

  # The assistant's page: its gate licensed. No CLI is needed, since the
  # card also configures the API backends (spec 059).
  defp assistant_page?, do: Availability.licensed?()

  defp refuse_system_only(event, socket) do
    Logger.warning(
      "[AdminLive] #{event} refused for user #{socket.assigns.current_user.id}: " <>
        "admitted to the System pages only"
    )

    {:noreply, socket}
  end

  # The ids of the pages this installation shows this visitor, in order.
  defp assign_shown_pages(socket) do
    multi_user? = AlterneraProxy.Licensing.feature_enabled?(:multi_user)
    system_only? = socket.assigns.system_only?

    shown? = fn
      "email" -> multi_user?
      "allowed_addresses" -> multi_user?
      "assistant" -> assistant_page?()
      "license" -> AlterneraProxy.Licensing.pro_edition?() and not system_only?
      _list_page -> not system_only?
    end

    shown = for {id, _label, _group} <- @pages, shown?.(id), do: id

    socket
    |> assign(:shown_pages, shown)
    |> assign(:multi_user?, multi_user?)
    |> assign(:system_tab?, Enum.any?(@system_pages, &(&1 in shown)))
  end

  # `system` is the old System tab: the first System page shown. A page that
  # does not show, or an id this page does not know, lands on the first page
  # that does (Tenants, or the first System page on a System-only visit).
  defp resolve_tab("system", shown) do
    Enum.find(@system_pages, &(&1 in shown)) || first_page(shown)
  end

  defp resolve_tab(tab, shown) do
    if tab in shown, do: tab, else: first_page(shown)
  end

  defp first_page(shown), do: if(@default_tab in shown, do: @default_tab, else: hd(shown))

  # A settings page reports its unsaved count while it is mounted, and
  # nothing when it unmounts: another page has nothing unsaved.
  defp forget_dirty_on_page_change(socket, previous_tab) do
    if socket.assigns.active_tab == previous_tab,
      do: socket,
      else: socket |> assign(:page_dirty, 0) |> clear_pending_tab()
  end

  defp clear_pending_tab(socket) do
    socket
    |> assign(:pending_tab, nil)
    |> assign(:leave_to, nil)
  end

  # The header's counts: read on mount and again whenever the page changes,
  # not on every search keystroke or sort.
  defp refresh_counts(socket, previous_tab) do
    if socket.assigns.active_tab == previous_tab, do: socket, else: assign_counts(socket)
  end

  defp assign_counts(%{assigns: %{system_only?: true}} = socket) do
    socket
    |> assign(:tenant_count, nil)
    |> assign(:user_count, nil)
  end

  defp assign_counts(socket) do
    actor = socket.assigns.current_user

    socket
    |> assign(:tenant_count, count(Tenant, actor))
    |> assign(:user_count, count(User, actor))
  end

  defp count(resource, actor) do
    case Ash.count(resource, actor: actor) do
      {:ok, count} ->
        count

      {:error, error} ->
        Logger.warning("[AdminLive] could not count #{inspect(resource)}: #{inspect(error)}")
        nil
    end
  end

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
