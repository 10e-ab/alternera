defmodule AlterneraWeb.Components.Sidebar do
  @moduledoc """
  The frame around every signed-in page (`Layouts.app`): the sidebar on the
  left and the bar over the page.

  Top to bottom the sidebar holds the logo, where you are (the tenant and
  the environment, the `:context` slot), the command palette, where you can
  go, and at its foot the Workbench, Settings, Admin, Docs, the user's menu
  and Fold sidebar. Only the middle scrolls, so the foot is always in view.

  The middle is the main menu, or, on a page with sections of its own (the
  `sections` slot: Live's lists, Settings, a tenant, a spec), those in its place, under a
  row back to the main menu. That row only flips which of the two shows
  (`data-menu` on `#app-sidebar`), in the browser; the next page opens on
  its own sections again. A list with quick filters under it
  (`Components.QuickFilters`) folds to its current entry by its title
  (`foldable` on the slot).

  Folded, the sidebar is a strip of icons, each with its name as the
  browser's tooltip. Folding is the user's choice, kept in this browser like
  the theme (`data-sidebar` on `<html>`, root.html.heex), and the sidebar
  folds by itself where the page would have too little room: the `folded`
  variant in app.css says when. Below 48rem it is a
  drawer the page bar's Menu button opens (`data-open`).

  Each G shortcut sits on exactly one link here. The menu that does not show
  is marked `data-palette-collapsed`, so the shortcuts and the palette
  still find its links.
  """
  use AlterneraWeb, :html

  alias Alternera.TenantFeatures
  alias AlterneraWeb.Live.Shared.AdminReturn

  attr :current_user, :map, default: nil
  attr :current_scope, :map, default: nil
  attr :current_uri, :string, default: nil
  attr :active_section, :atom, default: nil
  attr :alerts_count, :integer, default: nil
  attr :sections, :list, default: [], doc: "`Layouts.app`'s `:sections` slot"
  attr :heading, :list, default: [], doc: "`Layouts.app`'s `:heading` slot, for its crumbs"
  slot :context, doc: "the tenant and environment pickers"

  # Written as calls over `@current_uri` in the template, not derived into
  # the assigns: see `Layouts.app/1`.
  def sidebar(assigns) do
    ~H"""
    <div class="alternera-sidebar-backdrop" data-sidebar-close aria-hidden="true"></div>
    <header
      id="app-sidebar"
      class="alternera-sidebar"
      phx-hook="AppSidebar"
      data-view={if @sections != [], do: "sections", else: "menu"}
    >
      <div class="alternera-sidebar-head" data-palette-global>
        <.link
          navigate="/"
          class="flex items-center gap-2 whitespace-nowrap"
          aria-label="Alternera"
          title="Alternera"
          data-palette-exclude
        >
          <.icon name="hero-signal" class="w-6 h-6 text-blue-600" />
          <span class="text-base font-bold text-gray-900 dark:text-white folded:hidden">
            Alternera
          </span>
        </.link>
      </div>

      <div
        :if={@context != []}
        id="header-context"
        class="alternera-header-context"
        data-palette-global
      >
        {render_slot(@context)}
      </div>

      <button
        type="button"
        x-data="paletteButton"
        x-on:click="requestPalette"
        class="alternera-sidebar-search"
        title="Search or jump to…"
        aria-label="Command palette"
        data-palette-exclude
      >
        <.icon name="hero-magnifying-glass" class="w-4 h-4 shrink-0" />
        <span class="flex-1 text-left truncate folded:hidden">Search or jump to…</span>
        <span x-cloak x-text="shortcutLabel" class="alternera-kbd folded:hidden">⌘K</span>
      </button>

      <div class="alternera-sidebar-body" data-sidebar-body>
        <div class="alternera-sidebar-scroll" data-sidebar-scroll>
          <div
            :for={section <- @sections}
            id="page-sections"
            class="alternera-sidebar-sections"
            data-palette-collapsed
          >
            <button
              type="button"
              id="sidebar-main-menu"
              class="alternera-sidebar-link w-full"
              data-sidebar-view="menu"
              title="Main menu"
            >
              <.icon name="hero-arrow-left" class="w-4 h-4 shrink-0" />
              <span class="folded:sr-only">Main menu</span>
            </button>
            <.back_row back={parent(@heading)} id="sidebar-back" />
            <%!-- Folded or not is the browser's (the hook): it keeps
                 `aria-expanded` and the title right. --%>
            <button
              :if={section[:foldable]}
              type="button"
              id="sidebar-list-fold"
              class="alternera-sidebar-title alternera-sidebar-list-fold"
              data-sidebar-list-fold={section.title}
              aria-expanded="true"
              title="Show only the current one"
              data-palette-exclude
            >
              <span class="min-w-0 truncate">{section.title}</span>
              <.disclosure_chevron size={:sm} spin={false} />
            </button>
            <div :if={!section[:foldable]} class="alternera-sidebar-title" title={section.title}>
              <div class="folded:sr-only">
                <span :if={section[:kind]} class="block text-xs text-gray-500 dark:text-gray-400">
                  {section.kind}
                </span>
                <span class="block break-words text-sm font-semibold text-gray-900 dark:text-white">
                  {section.title}
                </span>
              </div>
            </div>
            {render_slot(section)}
          </div>

          <nav
            id="main-nav-links"
            class="alternera-sidebar-menu"
            aria-label="Main menu"
            data-palette-global
            data-palette-section="Navigation"
            data-palette-collapsed
          >
            <.back_row back={parent(@heading)} id="sidebar-menu-back" />
            <.nav_group label="Traffic">
              <.nav_link
                navigate={"/monitor" <> nav_query(@current_uri)}
                active={@active_section == :monitor}
                icon="hero-eye"
                label="Live"
                shortcut="G L"
              />
              <.nav_link
                navigate={"/search" <> nav_query(@current_uri)}
                active={@active_section == :search}
                icon="hero-magnifying-glass"
                label="Search"
                shortcut="G S"
              />
            </.nav_group>
            <.nav_group
              :if={
                nav_feature?(@current_user, :pipelines) or nav_feature?(@current_user, :tests) or
                  nav_feature?(@current_user, :resources)
              }
              label="Build"
            >
              <.nav_link
                :if={nav_feature?(@current_user, :pipelines)}
                navigate={"/pipelines" <> nav_query(@current_uri)}
                active={@active_section == :pipelines}
                icon="hero-share"
                label="Pipelines"
                shortcut="G P"
              />
              <.nav_link
                :if={nav_feature?(@current_user, :tests)}
                navigate={"/tests" <> nav_query(@current_uri)}
                active={@active_section == :tests}
                icon="hero-beaker"
                label="Tests"
                shortcut="G T"
              />
              <.nav_link
                :if={
                  nav_feature?(@current_user, :migrations) and nav_feature?(@current_user, :pipelines)
                }
                navigate={"/migrations" <> nav_query(@current_uri)}
                active={@active_section == :migrations}
                icon="hero-arrows-right-left"
                label="Migrations"
                shortcut="G M"
              />
              <%!-- Resources (spec 069): only with the licence and a resource package in the build. --%>
              <.nav_link
                :if={nav_feature?(@current_user, :resources)}
                navigate={"/resources" <> nav_query(@current_uri)}
                active={@active_section == :resources}
                icon="hero-table-cells"
                label="Resources"
                shortcut="G R"
              />
            </.nav_group>
            <.nav_group
              :if={nav_feature?(@current_user, :systems) or nav_feature?(@current_user, :specs)}
              label="Landscape"
            >
              <.nav_link
                :if={nav_feature?(@current_user, :systems)}
                navigate={"/systems" <> nav_query(@current_uri)}
                active={@active_section == :systems}
                icon="hero-server-stack"
                label="Systems"
                shortcut="G Y"
              />
              <.nav_link
                :if={nav_feature?(@current_user, :specs)}
                navigate={"/specs" <> nav_query(@current_uri)}
                active={@active_section == :specs}
                icon="hero-clipboard-document-check"
                label="Specs"
                shortcut="G W"
              />
            </.nav_group>
            <.nav_group
              :if={nav_feature?(@current_user, :alerts) or nav_feature?(@current_user, :observatory)}
              label="Operations"
            >
              <%!-- Alerts carries the open alerts nobody has as its count. --%>
              <.nav_link
                :if={nav_feature?(@current_user, :alerts)}
                navigate={"/alerts" <> nav_query(@current_uri)}
                active={@active_section == :alerts}
                icon="hero-bell"
                label="Alerts"
                shortcut="G E"
                id="header-alerts"
                count={@alerts_count}
                count_label="open, nobody has it"
              />
              <.nav_link
                :if={nav_feature?(@current_user, :observatory)}
                navigate={"/observatory" <> observatory_nav_query(@current_uri)}
                active={@active_section == :observatory}
                icon="hero-chart-bar-square"
                label="Observatory"
                shortcut="G O"
              />
            </.nav_group>
          </nav>
        </div>

        <div class="alternera-sidebar-foot" data-palette-global>
          <%!-- The Workbench switcher (`Workbench.Switcher`), drawn by the
             Workbench: the hook catches the click (`data-workbench-switcher`).
             The label is the active Workbench's name and tab count, copied in
             by the hook from `#workbench-state`, so it sits in
             `phx-update="ignore"`. Shown only while a Workbench is on the
             page (`html[data-workbench-ready]` in app.css): a page of another
             live_session has none. --%>
          <button
            :if={@current_user}
            type="button"
            id="workbench-switcher-toggle"
            data-workbench-switcher
            aria-haspopup="dialog"
            aria-label="Workbenches"
            title="Workbenches: open, switch, name or save the Workbench's tabs"
            data-palette-section="Actions"
            data-palette-order="990"
            class="alternera-sidebar-link alternera-workbench-toggle w-full"
          >
            <.icon name="hero-briefcase" class="w-[18px] h-[18px] shrink-0" />
            <span
              id="workbench-header-label"
              phx-update="ignore"
              class="flex min-w-0 flex-1 items-center gap-1 folded:contents"
            >
              <span data-workbench-name class="truncate folded:hidden">Workbench</span>
              <span data-workbench-count class="alternera-sidebar-badge tabular-nums"></span>
            </span>
          </button>

          <div data-palette-section="Navigation" data-palette-collapsed>
            <.nav_link
              navigate={"/settings" <> nav_query(@current_uri)}
              active={@active_section == :settings}
              icon="hero-cog-6-tooth"
              label="Settings"
              shortcut="G ,"
            />
            <.nav_link
              :if={admin_href(@current_user, @current_uri)}
              navigate={admin_href(@current_user, @current_uri)}
              active={@active_section == :admin}
              icon="hero-shield-check"
              label="Admin"
              shortcut="G A"
            />
            <.nav_link
              id="header-docs"
              navigate={~p"/docs"}
              active={@active_section == :docs}
              icon="hero-question-mark-circle"
              label="Docs"
              shortcut="G D"
            />
          </div>

          <.user_menu
            :if={@current_user}
            current_user={@current_user}
            current_scope={@current_scope}
          />

          <%!-- Its words follow the fold, which only the browser knows: the
             hook keeps the title, the name and `aria-expanded` right. --%>
          <button
            type="button"
            id="sidebar-fold"
            class="alternera-sidebar-link alternera-sidebar-fold w-full"
            data-sidebar-fold
            aria-controls="app-sidebar"
            aria-expanded="true"
            title="Fold the sidebar"
            data-palette-exclude
          >
            <.icon
              name="hero-chevron-double-left"
              class="w-[18px] h-[18px] shrink-0 folded:rotate-180"
            />
            <span class="folded:sr-only" data-sidebar-fold-label>Fold sidebar</span>
          </button>
        </div>
      </div>
    </header>
    """
  end

  attr :active_section, :atom, default: nil
  attr :assistant?, :boolean, default: false
  attr :assistant_open?, :boolean, default: false

  attr :heading, :list,
    default: [],
    doc: "the page's name in place of the section's: `Layouts.app`'s `:heading` slot"

  attr :actions, :list,
    default: [],
    doc: "the page's own actions: `Layouts.app`'s `:actions` slot"

  slot :inner_block, doc: "extras before the Assistant button"

  @doc """
  The bar over the page: which section of the app this is, and on the right
  the Assistant's button. The page puts its own heading and actions in it.
  Where the bar is narrow a word marked `alternera-bar-label` is hidden; on a phone the actions take a row
  too, and the Menu button opens the sidebar. The height of its first row is
  `--alternera-page-bar` in app.css.
  """
  def page_bar(assigns) do
    ~H"""
    <div
      id="page-bar"
      class={["alternera-page-bar", @assistant_open? && "sm:mr-[28rem]"]}
      data-assistant={@assistant_open? && "open"}
    >
      <div class="alternera-page-bar-row">
        <button
          type="button"
          id="main-nav-toggle"
          class="alternera-icon-btn -ml-2 p-2 md:hidden"
          aria-label="Menu"
          title="Menu"
          aria-controls="app-sidebar"
          aria-expanded="false"
          data-sidebar-open
          data-palette-exclude
        >
          <.icon name="hero-bars-3" class="w-5 h-5" />
        </button>
        <span
          :if={@heading == []}
          class="min-w-0 truncate text-sm font-medium text-gray-600 dark:text-gray-300"
        >
          {section_label(@active_section)}
        </span>
        <%= for heading <- @heading do %>
          {render_slot(heading, heading[:crumbs] || [])}
        <% end %>
        <%!-- The current one of the page's own sections, while the sidebar
           shows only its icon or is a drawer; the AppSidebar hook writes it. --%>
        <span
          id="page-bar-section"
          phx-update="ignore"
          class="alternera-page-bar-section min-w-0 truncate text-sm font-medium text-gray-900 dark:text-white"
        ></span>
        <span class="alternera-page-bar-space"></span>
        {render_slot(@inner_block)}
        <div :if={@actions != []} class="alternera-page-bar-actions" data-palette-section="Actions">
          {render_slot(@actions)}
        </div>
        <%!-- Assistant sidebar toggle (spec 057): super admins, while available --%>
        <button
          :if={@assistant?}
          type="button"
          id="assistant-toggle"
          phx-click="assistant_toggle"
          data-shortcut="G ?"
          data-palette-global
          aria-label="Assistant"
          aria-pressed={to_string(@assistant_open?)}
          title="Assistant (G ?)"
          data-palette-section="Actions"
          data-palette-order="990"
          class="alternera-nav-link gap-1.5"
        >
          <.icon name="hero-sparkles" class="w-4 h-4" />
          <span class="alternera-bar-label">Assistant</span>
        </button>
      </div>
    </div>
    """
  end

  defp section_label(nil), do: nil
  defp section_label(:monitor), do: "Live"
  defp section_label(section), do: section |> to_string() |> String.capitalize()

  attr :back, :any, default: nil, doc: "`{label, path}`, or nil for no row"
  attr :id, :string, required: true

  # What the page belongs to (its last crumb that is a page), in both of the
  # sidebar's views. Its arrow differs from Main menu's: folded, the icon is
  # all there is. The command palette has it from the crumbs. The anchor is
  # written out for the reason `nav_link/1` gives.
  defp back_row(assigns) do
    ~H"""
    <a
      :if={@back}
      id={@id}
      href={elem(@back, 1)}
      data-phx-link="redirect"
      data-phx-link-state="push"
      data-palette-exclude
      class="alternera-sidebar-link"
      title={"Back to #{elem(@back, 0)}"}
    >
      <.icon name="hero-arrow-uturn-left" class="w-4 h-4 shrink-0" />
      <span class="truncate folded:sr-only">Back to {elem(@back, 0)}</span>
    </a>
    """
  end

  defp parent(heading) do
    heading
    |> Enum.flat_map(&(&1[:crumbs] || []))
    |> Enum.reverse()
    |> Enum.find(fn {_label, path} -> path end)
  end

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp nav_group(assigns) do
    ~H"""
    <div class="alternera-sidebar-group">
      <h2>{@label}</h2>
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :navigate, :string, required: true
  attr :active, :boolean, default: false
  attr :icon, :string, required: true
  attr :label, :string, required: true
  attr :shortcut, :string, required: true
  attr :id, :string, default: nil
  attr :count, :integer, default: nil, doc: "a count shown after the label when above 0"
  attr :count_label, :string, default: nil

  # The anchor is written out rather than routed through `<.link navigate=>` on
  # purpose. `link/1` declares everything except href as `attr :rest, :global`
  # and renders it as a single `{@rest}` attribute spread, which LiveView cannot
  # diff apart: the href changes on every URL patch, so class, title and
  # data-shortcut were re-sent with it every time — about half of each patch
  # diff, for bytes that never change. Spelled out here, only the href moves.
  # data-phx-link/-state are what `link/1` emits for live navigation.
  #
  # During a live navigation (>200ms) the icon cross-fades into a spinner
  # (LiveView puts phx-click-loading on the link).
  defp nav_link(assigns) do
    ~H"""
    <a
      id={@id}
      href={@navigate}
      data-phx-link="redirect"
      data-phx-link-state="push"
      data-shortcut={@shortcut}
      class={["alternera-sidebar-link", @active && "alternera-nav-link-active"]}
      aria-current={@active && "page"}
      title={@label}
    >
      <span class="relative inline-flex shrink-0 w-[18px] h-[18px]">
        <.icon name={@icon} class="delayed-spinner-original w-full h-full" />
        <.icon
          name="hero-arrow-path"
          class="delayed-spinner absolute inset-0 w-full h-full animate-spin"
        />
      </span>
      <span class="flex-1 truncate folded:sr-only">{@label}</span>
      <span
        :if={@count && @count > 0}
        id={@id && "#{@id}-count"}
        class="alternera-nav-count alternera-sidebar-count"
        title={"#{@count} #{@count_label}"}
      >
        {@count}<span :if={@count_label} class="sr-only">{" #{@count_label}"}</span>
      </span>
    </a>
    """
  end

  attr :current_user, :map, required: true
  attr :current_scope, :map, default: nil

  # The menu under the user's name: who is signed in, the theme and Sign out.
  defp user_menu(assigns) do
    ~H"""
    <.actions_menu
      id="header-user-menu"
      class="relative w-full"
      palette_scope=""
      width="w-60"
      fixed
      trigger_id="header-user-button"
      trigger_class="alternera-sidebar-link w-full"
    >
      <:trigger>
        <span class="alternera-header-avatar" aria-hidden="true">
          {user_initials(@current_user)}
        </span>
        <span class="truncate folded:sr-only">{user_display(@current_user)}</span>
        <span class="sr-only">Your menu</span>
      </:trigger>
      <:group>
        <div class="px-4 py-2 text-xs text-gray-500 dark:text-gray-300 truncate" data-palette-exclude>
          Signed in as
          <span class="block text-sm text-gray-900 dark:text-gray-100 truncate">
            {user_display(@current_user)}
          </span>
        </div>
      </:group>
      <:group>
        <div class="px-4 pt-1 pb-2" data-palette-exclude>
          <span class="block text-xs text-gray-500 dark:text-gray-300 mb-1.5">Theme</span>
          <div class="alternera-segmented w-full" role="group" aria-label="Theme">
            <button
              :for={
                {theme, label, icon} <- [
                  {"light", "Light", "hero-sun-micro"},
                  {"dark", "Dark", "hero-moon-micro"},
                  {"system", "System", "hero-computer-desktop-micro"}
                ]
              }
              type="button"
              class="alternera-segment alternera-theme-segment flex-1 inline-flex items-center justify-center px-2"
              phx-click={JS.dispatch("phx:set-theme")}
              data-phx-theme={theme}
              title={"#{label} theme"}
            >
              <.icon name={icon} class="size-4" />
              <span class="ml-1">{label}</span>
            </button>
          </div>
          <span class="block text-xs text-gray-500 dark:text-gray-300 mt-3 mb-1.5">
            Text width
          </span>
          <div class="alternera-segmented w-full" role="group" aria-label="Text width">
            <button
              :for={
                {width, label, title} <- [
                  {"readable", "Readable", "Written text stops at 100 characters a line"},
                  {"full", "Full", "Written text uses the whole width"}
                ]
              }
              type="button"
              id={"header-text-width-#{width}"}
              class="alternera-segment alternera-text-width-segment flex-1 px-2"
              phx-click={JS.dispatch("alternera:set-text-width")}
              data-text-width={width}
              title={title}
            >
              {label}
            </button>
          </div>
        </div>
      </:group>
      <:group :if={@current_scope}>
        <.link
          href="/sign-out"
          method="delete"
          id="header-sign-out"
          data-palette-section="Actions"
          data-palette-order="999"
          class="alternera-menu-item alternera-menu-item-danger"
        >
          <.icon name="hero-arrow-right-on-rectangle" class="w-4 h-4 mr-2" /> Sign out
        </.link>
      </:group>
    </.actions_menu>
    """
  end

  # Where Admin goes for this user, or nil when there is no Admin: a super
  # admin's own admin area, else the tenant's admin page.
  defp admin_href(nil, _current_uri), do: nil

  defp admin_href(user, current_uri) do
    cond do
      Map.get(user, :is_super_admin) &&
          Alternera.Licensing.feature_enabled?(:super_admin_bypass) ->
        AdminReturn.target(nav_query(current_uri))

      Map.get(user, :current_tenant_id) ->
        "/tenants/#{user.current_tenant_id}" <> nav_query(current_uri)

      true ->
        nil
    end
  end

  defp user_display(user) do
    case Map.get(user, :name) do
      name when is_binary(name) and name != "" -> name
      _ -> to_string(Map.get(user, :email) || "")
    end
  end

  # Two letters for the avatar: the name's first two words, else the
  # email's local part.
  defp user_initials(user) do
    case Map.get(user, :name) do
      name when is_binary(name) and name != "" ->
        initials(name)

      _ ->
        user
        |> Map.get(:email)
        |> to_string()
        |> String.split("@")
        |> hd()
        |> String.slice(0, 2)
        |> String.upcase()
    end
  end

  # Every param only the Observatory reads. The list had drifted behind
  # the filter panel — `filter_payload`, `filter_protocol`,
  # `filter_suite` and `filter_target` were riding along to /monitor and
  # /search, where they mean nothing, and `filter_run_id` would have
  # been the fifth.
  @observatory_only_params ~w(trends_tab protocol scenario trends_collapsed filters_collapsed
                              filter_type filter_status filter_payload filter_protocol
                              filter_suite filter_target filter_run_id)

  # The query every nav link except the Observatory's carries: the current
  # page's params, less the Observatory-only ones. Each LiveView maintains its
  # own current_uri with the params it wants to preserve, including params from
  # other pages (like tests_tab when on /monitor).
  #
  # URI.query_decoder, not URI.decode_query: it keeps duplicate keys like
  # methods[]=GET&methods[]=POST, which decode_query collapses to one value.
  # Whether the header has an entry for feature `id`: the installation has
  # it, the tab's tenant did not turn it off (`Alternera.TenantFeatures`),
  # and, for Resources, the build holds a resource package.
  defp nav_feature?(user, id) do
    TenantFeatures.on?(user && Map.get(user, :current_tenant_id), id) and
      (id != :resources or Alternera.Resources.Registry.all() != [])
  end

  defp nav_query(nil), do: ""

  defp nav_query(current_uri) do
    case URI.parse(current_uri).query do
      nil ->
        ""

      query ->
        cleaned =
          query
          |> URI.query_decoder()
          |> Enum.reject(fn {key, _val} -> key in @observatory_only_params end)

        if cleaned != [], do: "?" <> URI.encode_query(cleaned), else: ""
    end
  end

  # The Observatory link preserves every current param.
  defp observatory_nav_query(nil), do: ""

  defp observatory_nav_query(current_uri) do
    case URI.parse(current_uri).query do
      nil -> ""
      query -> "?" <> query
    end
  end

  @doc "Two letters for a name: its first two words, or the one word's first two letters."
  def initials(name) do
    case String.split(name) do
      [] -> "?"
      [one] -> one |> String.slice(0, 2) |> String.upcase()
      words -> words |> Enum.take(2) |> Enum.map_join(&String.first/1) |> String.upcase()
    end
  end
end
