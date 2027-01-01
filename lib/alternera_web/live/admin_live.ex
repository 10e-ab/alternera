defmodule AlterneraWeb.AdminLive do
  @moduledoc """
  The installation's Admin page, for super administrators: what belongs to
  the whole installation rather than to one tenant (each tenant has its own
  page, `AlterneraWeb.TenantShowLive`).

  A grouped side navigation (`AlterneraWeb.Components.SideNav`, a select
  on phones) picks the page, kept in `?admin_tab=`. `pages/0` lists them in
  order with their group:

    * **People:** Tenants (`TenantsTab`), Users (`UsersTab`)
    * **Security:** Trusted roots (`TrustedRootsTab`: the roots upstream TLS
      dials trust and the certificates they refuse,
      `Alternera.SSL.TrustStore`), Allowed addresses
      (`AllowedAddressesPage`: the hosts the SSRF guard lets through)
    * **Services:** Email (`EmailPage`, the outbound SMTP relay) and
      Assistant (`AlterneraWeb.Admin.AssistantCard`)
    * **Installation:** Notifications (`NotificationsTab`: `Notification`
      rows with a `nil` tenant_id, which belong to no tenant and so never
      appear on a tenant's own Notifications page; the side navigation counts
      the pending ones), Offline mode (`OfflineModePage`: the Database offline
      mode, `Alternera.DatabaseOfflineMode`), Resource packages
      (`ResourcePackagesTab`: resource packages that left the build with
      their data still in the database, `Alternera.Resources.Orphans`)
      and License
      (`AlterneraWeb.Components.LicenseCard`, the standing of the
      licence key, `Alternera.Licensing.status/0`, recomputed on every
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
  still run the assistant on an API backend). Those three, the old System tab
  split in three, and Offline mode, which needs no gate, are the System pages
  (`system_pages/0`); `@system_tab?` is whether any of them shows. A page id that does not show, or one this
  page does not know, lands on the first page that does.

  ## Old links

  `?admin_tab=system`, the old System tab's id, opens the first System page
  the installation shows (Email, else Allowed addresses, else Assistant, else
  Offline mode).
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
  are refused. The sidebar's Admin link does not lead there (it goes to the
  tenant page without the bypass), so the tenant page's "System settings"
  entry is the way in, shown by `system_only_offered?/1`.

  Without `:multi_user` (the Free edition: one user, the super admin) the
  assistant's card is the only System page they would have, so they are not
  sent here at all: the tenant page's Assistant section renders the same card
  instead.

  ## Unsaved changes

  Email, Allowed addresses, Assistant and Offline mode edit in place with a save bar
  (`AlterneraWeb.Components.SaveBar`). Each reports its count of unsaved
  changes with `{:admin_page_dirty, count}`; picking another entry in the side
  navigation while it is above zero asks first in that bar (`@leave_to`), and
  **Discard and leave** goes on.

  ## While the database is away

  The page opens then too (`AlterneraWeb.OfflineGuard`), on Offline mode when no
  other is asked for. That one works; each of the others is a notice
  (`@tab_waits?`), and nothing is counted. It is loaded again when the
  database is back. A page that was open keeps the section it shows, with what
  was typed there, and the others are the same notice until then.
  """

  use AlterneraWeb, :live_view
  use AlterneraWeb.PaletteAction
  import AlterneraWeb.NotificationHelpers
  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]
  import AlterneraWeb.Components.StatLine, only: [stat_line: 1]
  require Logger

  alias Alternera.Accounts.{Tenant, User}
  alias Alternera.Assistant.Availability
  alias Alternera.Proxy.SignInCopy
  alias AlterneraWeb.Admin.{TenantsTab, UsersTab}
  alias AlterneraWeb.Components.LicenseCard
  alias AlterneraWeb.Live.Hooks.VisibilityHook
  alias AlterneraWeb.Live.Shared.AdminReturn
  alias AlterneraWeb.Live.Shared.Pagination
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers

  @works_offline true

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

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
    {"offline_mode", "Offline mode", "Installation"},
    {"plugins", "Plugins", "Installation"},
    {"resource_packages", "Resource packages", "Installation"},
    {"license", "License", "Installation"}
  ]

  @page_labels Map.new(@pages, fn {id, label, _group} -> {id, label} end)

  # The installation's settings: the old System tab's three cards, each a page
  # of its own now, and the offline mode.
  @system_pages ~w(email allowed_addresses assistant offline_mode)

  @doc "The pages as `{id, label, group}`, in the side navigation's order."
  @spec pages() :: [{String.t(), String.t(), String.t()}]
  def pages, do: @pages

  @doc "The installation's settings pages; `?admin_tab=system` opens the first one shown."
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
      Alternera.Licensing.feature_enabled?(:multi_user) and
      not Alternera.Licensing.feature_enabled?(:super_admin_bypass) and
      assistant_page?()
  end

  @doc """
  Whether `user` may open the System pages here, by either way in: what a link
  to one of them on another page asks first.
  """
  @spec system_pages_open?(map()) :: boolean()
  def system_pages_open?(user) do
    user.is_super_admin == true and
      (Alternera.Licensing.feature_enabled?(:super_admin_bypass) or system_only_offered?(user))
  end

  @impl true
  def mount(params, _session, socket) do
    current_user = socket.assigns.current_user
    bypass? = Alternera.Licensing.feature_enabled?(:super_admin_bypass)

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
        |> assign(:page_title, "Admin")
        |> assign(:active_tab, nil)
        |> assign(:system_only?, system_only?)
        |> assign(:opened_offline?, SignInCopy.away?())
        |> assign(:tab_waits?, SignInCopy.away?())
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
        # Tenant tab params
        |> assign(:tenant_search, "")
        |> assign(:tenant_sort_field, :inserted_at)
        |> assign(:tenant_sort_direction, :desc)
        |> assign(:tenant_page, 1)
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
      default = if socket.assigns.opened_offline?, do: "offline_mode", else: @default_tab
      requested = params["admin_tab"] || socket.assigns.active_tab || default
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

      previous_tab = socket.assigns.active_tab

      socket =
        socket
        |> assign(:active_tab, tab)
        |> forget_dirty_on_page_change(previous_tab)
        |> assign_tab_waits(previous_tab)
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
    if Alternera.Licensing.feature_enabled?(:multi_user) do
      send_update(AlterneraWeb.Admin.UsersTab, id: "users-tab", show_create_modal: true)
    end

    {:noreply, socket}
  end

  def handle_event("palette_create_tenant", _params, socket) do
    send_update(AlterneraWeb.Admin.TenantsTab, id: "tenants-tab", show_create_modal: true)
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
    multi_user? = Alternera.Licensing.feature_enabled?(:multi_user)
    system_only? = socket.assigns.system_only?

    shown? = fn
      "email" -> multi_user?
      "allowed_addresses" -> multi_user?
      "assistant" -> assistant_page?()
      "offline_mode" -> true
      "license" -> Alternera.Licensing.pro_edition?() and not system_only?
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

  # A section that is opened now would have nothing to show; the one on screen
  # stays as it is.
  defp assign_tab_waits(%{assigns: %{active_tab: tab}} = socket, tab), do: socket
  defp assign_tab_waits(socket, _tab), do: assign(socket, :tab_waits?, SignInCopy.away?())

  @doc "Called by `AlterneraWeb.OfflineGuard`: a section that waited is opened now."
  def database_health_changed(%{assigns: %{tab_waits?: true, opened_offline?: false}} = socket) do
    if SignInCopy.away?(),
      do: socket,
      else: socket |> assign(:tab_waits?, false) |> assign_counts()
  end

  def database_health_changed(socket), do: socket

  # The header's counts: read on mount and again whenever the page changes,
  # not on every search keystroke or sort.
  defp refresh_counts(socket, previous_tab) do
    if socket.assigns.active_tab == previous_tab, do: socket, else: assign_counts(socket)
  end

  defp assign_counts(%{assigns: assigns} = socket)
       when assigns.system_only? or assigns.tab_waits? do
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
