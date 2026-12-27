defmodule AlterneraWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use AlterneraWeb, :html
  require Logger

  import AlterneraWeb.Components.CommandPalette

  alias Alternera.TenantFeatures
  alias AlterneraWeb.Live.Hooks.AssistantHook
  alias AlterneraWeb.Live.Shared.AdminReturn
  alias AlterneraWeb.ProxyMonitor.UrlHelpers

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  The Workbench (`AlterneraWeb.WorkbenchLive`), from the root layout:
  rendered only when the feature is on, a user is signed in and the page is
  a LiveView of the `:authenticated_routes` live_session, the pages it
  outlives navigations between. Nothing otherwise, which is the page as it
  was before the Workbench.

  A root LiveView next to the page's, not nested in it: a live navigation
  replaces only the page's LiveView, so this one is kept. `live_render/3`
  with a conn ignores `:id` and `:sticky` (they are for a LiveView nested in
  another), so neither is passed.
  """
  attr :conn, :any, default: nil

  def workbench(assigns) do
    ~H"""
    {if workbench?(@conn), do: live_render(@conn, AlterneraWeb.WorkbenchLive)}
    """
  end

  defp workbench?(%Plug.Conn{assigns: %{current_user: user}, private: private})
       when not is_nil(user) do
    match?({_view, _opts, %{name: :authenticated_routes}}, private[:phoenix_live_view]) and
      Alternera.Features.workbench_enabled?()
  end

  defp workbench?(_conn), do: false

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://hexdocs.pm/phoenix/scopes.html)"

  attr :current_user, :map,
    default: nil,
    doc: "the current authenticated user"

  attr :current_uri, :string,
    default: nil,
    doc: "the current request URI for preserving query params in navigation"

  attr :active_section, :atom,
    default: nil,
    doc: """
    Which nav item to highlight — :monitor, :search, :tests, :pipelines,
    :migrations, :resources, :systems, :specs, :alerts, :observatory, :docs, :settings or :admin; nil highlights none.

    A literal from the caller on purpose. This used to be derived from
    `current_uri` inside this function, and a value computed in a function
    component's body is marked changed on EVERY invocation: the assigns map is
    rebuilt from the call-site attrs, so `assign/3` never finds the key and
    always force-assigns. That made `active` look changed on every URL patch,
    and since `<.link>` takes class/title/data-shortcut through `attr :rest,
    :global` — one fused attribute spread that cannot be diffed apart — every
    nav item re-sent its full Tailwind class string. About half of each patch
    diff was bytes that had not changed.
    """

  attr :navbar_memory, :string,
    default: nil,
    doc: "optional memory usage to display in navbar (e.g. '2.7 MB')"

  attr :navbar_hibernating, :boolean,
    default: false,
    doc: "whether the LiveView process is in hibernation mode (tab hidden)"

  attr :persistent_notifications, :list,
    default: [],
    doc: "list of persistent notification records to display as banners"

  attr :user_tenants, :any,
    default: :not_loaded,
    doc: """
    The caller's `UserTenantMembership` list, loaded once per render by
    `LiveUserAuth.on_mount/4` — connected and disconnected alike — and forwarded
    to `<.tenant_switcher>`.

    `:not_loaded` means "fall back to a live query" — distinct from `[]`, which
    means "loaded, and this user has no tenants". It should no longer be the
    value anywhere in normal operation: `on_mount/4` needs the same list to
    resolve the tenant, so assigning it costs nothing and the fallback below is
    now only a safety net for a call site that forgot the attr.

    This MUST be passed by every authenticated call site. `app/1` is a function
    component: its assigns map is rebuilt from the call-site attrs on every
    invocation, so it never inherits the socket assign. Leaving it off does not
    fail loudly — it silently falls through to `:not_loaded` and makes the
    switcher re-run its fallback query on every render of every navbar page.
    """

  attr :default_tenant_id, :string,
    default: nil,
    doc: """
    The user's stored default tenant, from `LiveUserAuth`'s `:default_tenant_id`
    assign; distinct from the tenant this tab is viewing, which `?tenant_id=`
    can override.

    This is a function component, so the value only arrives when the page
    WRITES `default_tenant_id={...}` on its `<Layouts.app>` tag —
    `LiveUserAuth`'s socket assign does not reach here on its own. The `nil`
    default is what a dead render and a page that forgets both land on: it
    means "unknown", and the switcher footer then offers the action
    unconditionally rather than claiming a default it cannot see. The action is
    idempotent, so the cost of forgetting is a redundant offer, not a broken
    page.
    """

  attr :environment_picker, :map,
    default: nil,
    doc: """
    `%{environments, current}` from `AlterneraWeb.EnvironmentPicker`'s
    `:environment_picker` assign: the header's environment picker, shown
    when set. Like `user_tenants`, it arrives only when the page writes
    `environment_picker={@environment_picker}` on its `<Layouts.app>` tag.
    """

  attr :alerts_count, :integer,
    default: nil,
    doc: "Open alerts nobody has, beside Alerts in the header (`AlterneraWeb.AlertsCount`)."

  attr :static_changed?, :boolean,
    default: false,
    doc: """
    Whether this tab runs older JavaScript and CSS than the server, from
    `AlterneraWeb.StaticVersion`'s `:static_changed?` assign. Like
    `default_tenant_id`, it only arrives when the page writes
    `static_changed?={@static_changed?}` on its `<Layouts.app>` tag; the
    `false` default is what a dead render gets.
    """

  slot :inner_block, required: true

  def app(assigns) do
    # Nothing is derived into the assigns here. A function component gets a
    # fresh assigns map on every invocation, so `assign/3` never finds the key
    # and marks it changed — and this component is re-invoked on nearly every
    # parent render, because the whole page is its inner_block. The nav hrefs
    # used to be precomputed that way and were re-sent, unchanged, on every one
    # of those renders. Written as calls over `@current_uri` in the template,
    # they are re-evaluated only when the URL actually moves.
    #
    # Sticky, so the navbar stays in view while a page scrolls. z-40 keeps it
    # over page content (the tables' z-10/z-20 column handles) and under every
    # overlay: modals are z-50, the assistant sidebar 30 (60 while a dialog is
    # open), toasts 70 over all of them, and the command palette's z-40
    # backdrop comes later in the document. Sticky elements below it, like the
    # docs sidebars, stick at top-20 or lower to clear its 3.5rem.
    #
    # `data-palette-global`: the command palette keeps the header's entries
    # while a dialog or the Workbench covers the page, whose own it leaves out.
    ~H"""
    <%!-- Left to right: the logo, where you go (the section links, each
         with its name), then on the right where you are (the tenant and the
         environment, one compact chip), the tools (palette, Workbench,
         Assistant) and you (Settings, Admin, the bell, help and the avatar
         menu). Every control is h-8 on the bar's centre line. --%>
    <header
      data-palette-global
      class="sticky top-0 z-40 flex items-center gap-2 sm:gap-3 px-3 sm:px-6 2xl:px-8 h-14 bg-white dark:bg-gray-800 border-b border-gray-200 dark:border-gray-700"
    >
      <%!-- Logo (never shrinks: a box that could would let the name run
           under the links beside it). The name shows from 1700 px, where
           the bar has room for it beside every label. --%>
      <div class="shrink-0 flex items-center gap-3">
        <.link
          navigate="/"
          class="flex items-center gap-2 whitespace-nowrap shrink-0"
          aria-label="Alternera"
          data-palette-exclude
        >
          <.icon name="hero-signal" class="w-7 h-7 text-blue-600" />
          <span class="hidden min-[1700px]:inline text-lg font-bold text-gray-900 dark:text-white">
            Alternera
          </span>
        </.link>
        <div
          :if={show_navbar_memory?() && @navbar_memory}
          class="hidden xl:inline-flex items-center gap-1 whitespace-nowrap shrink-0"
        >
          <span
            :if={@navbar_hibernating}
            class="alternera-pill alternera-pill-green font-mono animate-pulse"
            title="Just woke from hibernation - memory was compacted"
          >
            <.icon name="hero-sun" class="w-3 h-3 mr-1" />
            {@navbar_memory}
          </span>
          <span
            :if={!@navbar_hibernating}
            class="alternera-pill alternera-pill-gray font-mono"
            title="LiveView process memory"
          >
            <.icon name="hero-cpu-chip" class="w-3 h-3 mr-1" />
            {@navbar_memory}
          </span>
          <button
            type="button"
            phx-click="run_gc"
            class="inline-flex items-center px-1.5 py-0.5 rounded text-xs font-medium bg-gray-100 hover:bg-gray-200 dark:bg-gray-700 dark:hover:bg-gray-600 text-gray-600 dark:text-gray-300 transition-colors"
            title="Run garbage collection"
            data-palette-exclude
          >
            GC
          </button>
        </div>
      </div>

      <%!-- Where you go: the sections, each with its name. From xl every
           one sits in the bar; between lg and xl Systems, Specs and Resources
           move into More, and the Observatory up to 2xl; below lg the row folds into the menu
           the Menu button opens (`data-open` on `#main-nav-links`, `.alternera-nav-links` in
           app.css), and More goes with it. The links in the row are the
           ones the G shortcuts and the palette use, wherever they are shown
           (`data-palette-collapsed`); More's copies are left out of the
           palette. --%>
      <nav
        class="flex items-center gap-1 shrink-0"
        aria-label="Main"
        data-palette-section="Navigation"
        phx-click-away={close_main_nav()}
        phx-window-keydown={close_main_nav()}
        phx-key="Escape"
      >
        <button
          type="button"
          id="main-nav-toggle"
          class="alternera-icon-btn p-1.5 sm:p-2 lg:hidden"
          aria-label="Menu"
          title="Menu"
          aria-controls="main-nav-links"
          aria-expanded="false"
          phx-click={toggle_main_nav()}
          data-palette-exclude
        >
          <.icon name="hero-bars-3" class="w-5 h-5" />
        </button>

        <div id="main-nav-links" class="alternera-nav-links" data-palette-collapsed>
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
          <.nav_link
            :if={nav_feature?(@current_user, :tests)}
            navigate={"/tests" <> nav_query(@current_uri)}
            active={@active_section == :tests}
            icon="hero-beaker"
            label="Tests"
            shortcut="G T"
          />
          <.nav_link
            :if={nav_feature?(@current_user, :pipelines)}
            navigate={"/pipelines" <> nav_query(@current_uri)}
            active={@active_section == :pipelines}
            icon="hero-share"
            label="Pipelines"
            shortcut="G P"
          />
          <%!-- Alerts: named, never folded into More, with the open alerts
               nobody has as its count. --%>
          <.nav_link
            :if={nav_feature?(@current_user, :alerts)}
            id="header-alerts"
            navigate={"/alerts" <> nav_query(@current_uri)}
            active={@active_section == :alerts}
            icon="hero-bell"
            label="Alerts"
            shortcut="G E"
            count={@alerts_count}
            count_label="open, nobody has it"
          />
          <.nav_link
            :if={nav_feature?(@current_user, :migrations) and nav_feature?(@current_user, :pipelines)}
            navigate={"/migrations" <> nav_query(@current_uri)}
            active={@active_section == :migrations}
            icon="hero-arrows-right-left"
            label="Migrations"
            shortcut="G M"
            class="lg:max-xl:hidden"
          />
          <.nav_link
            :if={nav_feature?(@current_user, :systems)}
            navigate={"/systems" <> nav_query(@current_uri)}
            active={@active_section == :systems}
            icon="hero-server-stack"
            label="Systems"
            shortcut="G Y"
            class="lg:max-xl:hidden"
          />
          <.nav_link
            :if={nav_feature?(@current_user, :specs)}
            navigate={"/specs" <> nav_query(@current_uri)}
            active={@active_section == :specs}
            icon="hero-clipboard-document-check"
            label="Specs"
            shortcut="G W"
            class="lg:max-xl:hidden"
          />
          <%!-- Resources (spec 069): only with the licence and a resource package in the build. --%>
          <.nav_link
            :if={nav_feature?(@current_user, :resources)}
            navigate={"/resources" <> nav_query(@current_uri)}
            active={@active_section == :resources}
            icon="hero-table-cells"
            label="Resources"
            shortcut="G R"
            class="lg:max-xl:hidden"
          />
          <.nav_link
            :if={nav_feature?(@current_user, :observatory)}
            navigate={"/observatory" <> observatory_nav_query(@current_uri)}
            active={@active_section == :observatory}
            icon="hero-chart-bar-square"
            label="Observatory"
            shortcut="G O"
            class="lg:max-2xl:hidden"
          />
          <%!-- On a phone the bar has no room for Settings, Admin and
               help: their copies sit in this menu (the bar's own links keep
               the shortcuts). --%>
          <.nav_link
            navigate={"/settings" <> nav_query(@current_uri)}
            active={@active_section == :settings}
            icon="hero-cog-6-tooth"
            label="Settings"
            palette={false}
            class="sm:hidden"
          />
          <.nav_link
            :if={admin_href(@current_user, @current_uri)}
            navigate={admin_href(@current_user, @current_uri)}
            active={@active_section == :admin}
            icon="hero-shield-check"
            label="Admin"
            palette={false}
            class="sm:hidden"
          />
          <.nav_link
            navigate={~p"/docs"}
            active={@active_section == :docs}
            icon="hero-question-mark-circle"
            label="Docs"
            palette={false}
            class="sm:hidden"
          />
        </div>

        <%!-- More: what the row has no room for. Systems, Specs and
             Resources between lg and xl; the Observatory, when it is on,
             up to 2xl. --%>
        <.actions_menu
          id="main-nav-more"
          palette_scope=""
          class={[
            "relative hidden",
            cond do
              nav_feature?(@current_user, :observatory) -> "lg:max-2xl:block"
              Enum.any?(more_sections(), &nav_feature?(@current_user, &1)) -> "lg:max-xl:block"
              true -> nil
            end
          ]}
          width="w-48"
          trigger_id="main-nav-more-button"
          trigger_class={[
            "alternera-nav-link",
            @active_section in more_sections() && "alternera-nav-link-active"
          ]}
        >
          <:trigger>
            More <.icon name="hero-chevron-down" class="w-3.5 h-3.5 ml-0.5" />
          </:trigger>
          <:group>
            <.nav_link
              :if={
                nav_feature?(@current_user, :migrations) and nav_feature?(@current_user, :pipelines)
              }
              navigate={"/migrations" <> nav_query(@current_uri)}
              active={@active_section == :migrations}
              icon="hero-arrows-right-left"
              label="Migrations"
              in_menu
              palette={false}
              class="xl:hidden"
            />
            <.nav_link
              :if={nav_feature?(@current_user, :systems)}
              navigate={"/systems" <> nav_query(@current_uri)}
              active={@active_section == :systems}
              icon="hero-server-stack"
              label="Systems"
              in_menu
              palette={false}
              class="xl:hidden"
            />
            <.nav_link
              :if={nav_feature?(@current_user, :specs)}
              navigate={"/specs" <> nav_query(@current_uri)}
              active={@active_section == :specs}
              icon="hero-clipboard-document-check"
              label="Specs"
              in_menu
              palette={false}
              class="xl:hidden"
            />
            <.nav_link
              :if={nav_feature?(@current_user, :resources)}
              navigate={"/resources" <> nav_query(@current_uri)}
              active={@active_section == :resources}
              icon="hero-table-cells"
              label="Resources"
              in_menu
              palette={false}
              class="xl:hidden"
            />
            <.nav_link
              :if={nav_feature?(@current_user, :observatory)}
              navigate={"/observatory" <> observatory_nav_query(@current_uri)}
              active={@active_section == :observatory}
              icon="hero-chart-bar-square"
              label="Observatory"
              in_menu
              palette={false}
              class="2xl:hidden"
            />
          </:group>
        </.actions_menu>
      </nav>

      <div class="flex-1"></div>

      <%!-- Where you are: the tenant and the environment this tab looks
           at, two pickers drawn as one compact chip. --%>
      <div
        :if={tenant_switcher?(@current_user) || @environment_picker}
        id="header-context"
        class="alternera-header-context"
      >
        <.tenant_switcher
          :if={tenant_switcher?(@current_user)}
          current_user={@current_user}
          current_uri={@current_uri}
          user_tenants={@user_tenants}
          default_tenant_id={@default_tenant_id}
        />
        <span
          :if={tenant_switcher?(@current_user) && @environment_picker}
          class="hidden sm:inline text-gray-400 dark:text-gray-500"
          aria-hidden="true"
        >
          /
        </span>
        <.environment_picker
          :if={@environment_picker}
          picker={@environment_picker}
          current_uri={@current_uri}
        />
      </div>

      <span class="alternera-header-sep max-sm:hidden" aria-hidden="true"></span>

      <%!-- Tools. --%>
      <div class="flex items-center gap-0.5 shrink-0">
        <%!-- Command palette --%>
        <button
          type="button"
          x-data="paletteButton"
          x-on:click="requestPalette"
          class="alternera-nav-link gap-1.5"
          title="Open command palette"
          aria-label="Command palette"
          data-palette-exclude
        >
          <.icon name="hero-magnifying-glass" class="w-4 h-4" />
          <span x-cloak x-text="shortcutLabel" class="alternera-kbd hidden 2xl:inline">
            Command K
          </span>
        </button>

        <%!-- The Workbench switcher (`Workbench.Switcher`), drawn by the
             Workbench: the hook catches the click (`data-workbench-switcher`).
             The label is the active Workbench's name and tab count, copied in
             by the hook from `#workbench-state`, so it sits in
             `phx-update="ignore"`. Shown only while a Workbench is on the
             page (`html[data-workbench-ready]` in app.css): a page of another
             live_session has none. Not on a phone, where the bar has no
             room for it. --%>
        <button
          :if={@current_user && Alternera.Features.workbench_enabled?()}
          type="button"
          id="workbench-switcher-toggle"
          data-workbench-switcher
          aria-haspopup="dialog"
          aria-label="Workbenches"
          title="Workbenches: open, switch, name or save the Workbench's tabs"
          data-palette-section="Actions"
          data-palette-order="990"
          class="alternera-nav-link alternera-workbench-toggle gap-1.5 max-sm:hidden"
        >
          <.icon name="hero-briefcase" class="w-4 h-4" />
          <span id="workbench-header-label" phx-update="ignore" class="flex items-center gap-1">
            <span data-workbench-name class="hidden 2xl:inline max-w-32 truncate">Workbench</span>
            <span data-workbench-count class="tabular-nums"></span>
          </span>
          <.icon name="hero-chevron-down" class="w-3 h-3" />
        </button>

        <%!-- Assistant sidebar toggle (spec 057): super admins, while available --%>
        <button
          :if={assistant_sidebar?(@current_user)}
          type="button"
          id="assistant-toggle"
          phx-click="assistant_toggle"
          data-shortcut="G ?"
          aria-label="Assistant"
          aria-pressed={to_string(Map.get(@current_user, :assistant_sidebar_open) == true)}
          title="Assistant (G ?)"
          data-palette-section="Actions"
          data-palette-order="990"
          class="alternera-nav-link gap-1.5"
        >
          <.icon name="hero-sparkles" class="w-4 h-4" />
          <span class="hidden 2xl:inline">Assistant</span>
        </button>
      </div>

      <span class="alternera-header-sep max-sm:hidden" aria-hidden="true"></span>

      <%!-- You: Settings and Admin (their names from xl, an icon below),
           help and the avatar menu. On a phone Settings, Admin and help are
           hidden here and shown as rows of the Menu button's list, whose
           copies the palette leaves out; `data-palette-collapsed` keeps these
           listed while hidden, so the palette still finds them. --%>
      <div
        class="flex items-center gap-0.5 shrink-0"
        data-palette-section="Navigation"
        data-palette-collapsed
      >
        <.nav_link
          navigate={"/settings" <> nav_query(@current_uri)}
          active={@active_section == :settings}
          icon="hero-cog-6-tooth"
          label="Settings"
          shortcut="G ,"
          compact
          class="max-sm:hidden"
        />
        <.nav_link
          :if={admin_href(@current_user, @current_uri)}
          navigate={admin_href(@current_user, @current_uri)}
          active={@active_section == :admin}
          icon="hero-shield-check"
          label="Admin"
          shortcut="G A"
          compact
          class="max-sm:hidden"
        />

        <%!-- Help: the user guide. --%>
        <a
          href={~p"/docs"}
          data-phx-link="redirect"
          data-phx-link-state="push"
          data-shortcut="G D"
          data-palette-section="Navigation"
          id="header-docs"
          class={[
            "alternera-nav-link alternera-nav-icon max-sm:hidden",
            @active_section == :docs && "alternera-nav-link-active"
          ]}
          aria-label="Docs"
          title="Docs"
          aria-current={@active_section == :docs && "page"}
        >
          <.icon name="hero-question-mark-circle" class="w-5 h-5" />
        </a>

        <.user_menu
          :if={@current_user}
          current_user={@current_user}
          current_scope={@current_scope}
        />
      </div>
    </header>

    <%!-- The banners sit under the header, where the open assistant
          sidebar (fixed, `sm:w-[28rem]`, from `top-14`) would cover their
          right end and the acknowledge button; they stop at its edge from
          the width it takes that much at (`sm`), where `<main>` waits for
          `lg`: a banner's × has no scrolling to reach it by. Below `sm`
          the sidebar takes the whole width. --%>
    <div
      id="layout-banners"
      class={assistant_sidebar_open?(@current_user) && "sm:mr-[28rem]"}
    >
      <div
        :for={notification <- Enum.take(@persistent_notifications, persistent_banner_cap())}
        data-persistent-notification={notification.severity}
        class={[
          "px-4 py-3 flex items-center justify-between border-b",
          notification.severity == :error &&
            "bg-white dark:bg-gray-800 border-gray-200 dark:border-gray-700 border-l-4 border-l-red-500 dark:border-l-red-500",
          notification.severity == :warning &&
            "bg-white dark:bg-gray-800 border-gray-200 dark:border-gray-700 border-l-4 border-l-amber-500 dark:border-l-amber-500",
          notification.severity == :info &&
            "bg-white dark:bg-gray-800 border-gray-200 dark:border-gray-700 border-l-4 border-l-blue-500 dark:border-l-blue-500"
        ]}
      >
        <div class="flex items-center gap-2 min-w-0">
          <.icon
            name={notification_icon(notification.severity)}
            class={[
              "w-5 h-5 flex-shrink-0",
              notification.severity == :error && "text-red-600 dark:text-red-400",
              notification.severity == :warning && "text-amber-600 dark:text-amber-400",
              notification.severity == :info && "text-blue-600 dark:text-blue-400"
            ]}
          />
          <span class={[
            "text-sm",
            notification.severity == :error && "text-gray-900 dark:text-gray-100",
            notification.severity == :warning && "text-gray-900 dark:text-gray-100",
            notification.severity == :info && "text-gray-900 dark:text-gray-100"
          ]}>
            <strong>{notification.title}</strong>
            <span class="hidden sm:inline">{" — " <> notification.message}</span>
          </span>
          <.link
            :if={notification.link}
            navigate={notification.link}
            class={[
              "text-sm underline flex-shrink-0",
              notification.severity == :error && "text-red-700 dark:text-red-300",
              notification.severity == :warning && "text-amber-700 dark:text-amber-300",
              notification.severity == :info && "text-blue-700 dark:text-blue-300"
            ]}
          >
            {notification.link_text || "View"}
          </.link>
        </div>
        <button
          phx-click="acknowledge_notification"
          phx-value-id={notification.id}
          class={[
            "ml-2 p-1 rounded-md flex-shrink-0 transition-colors",
            notification.severity == :error &&
              "text-gray-500 hover:text-gray-700 hover:bg-gray-100 dark:text-gray-400 dark:hover:text-gray-200 dark:hover:bg-gray-700",
            notification.severity == :warning &&
              "text-gray-500 hover:text-gray-700 hover:bg-gray-100 dark:text-gray-400 dark:hover:text-gray-200 dark:hover:bg-gray-700",
            notification.severity == :info &&
              "text-gray-500 hover:text-gray-700 hover:bg-gray-100 dark:text-gray-400 dark:hover:text-gray-200 dark:hover:bg-gray-700"
          ]}
          title="Acknowledge notification"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <div
        :if={length(@persistent_notifications) > persistent_banner_cap()}
        id="persistent-notifications-overflow"
        class="px-4 py-2 border-b border-gray-200 dark:border-gray-700 bg-gray-50 dark:bg-gray-800 text-sm text-gray-700 dark:text-gray-300"
      >
        {length(@persistent_notifications) - persistent_banner_cap()} more notifications are not shown — acknowledge one above to see the next.
      </div>

      <.new_version_strip :if={@static_changed?} />
    </div>

    <.command_palette />
    <.docs_palette_entries />

    <main class={[
      "px-4 pt-4 pb-6 sm:px-6",
      if(assistant_sidebar_open?(@current_user), do: "lg:pl-8 lg:pr-[30rem]", else: "lg:px-8")
    ]}>
      <%!-- Most pages open with a childless hook div (`PageVisibility`,
            `Download`); its `space-y-4` bottom margin collapsed up through
            the zero-height box and pushed every page 16px lower. --%>
      <div class="mx-auto max-w-none space-y-4 [&>[phx-hook]:not(:has(*))]:mb-0">
        {render_slot(@inner_block)}
      </div>
    </main>

    <.live_component
      :if={assistant_sidebar?(@current_user)}
      module={AlterneraWeb.Components.AssistantSidebar}
      id="assistant-sidebar"
      current_user={@current_user}
    />

    <.flash_group flash={@flash} />
    <div id="notification-container" phx-hook="Notification"></div>
    """
  end

  # The assistant sidebar and its toggle (spec 057, D4/D5): a user the
  # assistant is offered to in their current tenant
  # (`Assistant.Access.offered?/2`). A plain map without an id and a
  # current tenant (a component test's user) gets neither.
  defp assistant_sidebar?(user), do: AssistantHook.offered?(user)

  defp assistant_sidebar_open?(%{assistant_sidebar_open: true} = user),
    do: assistant_sidebar?(user)

  defp assistant_sidebar_open?(_user), do: false

  defp show_navbar_memory? do
    Application.get_env(:alternera, :show_navbar_memory, false)
  end

  # The tenant switcher: a signed-in user in a tenant, with more than one
  # tenant licensed.
  defp tenant_switcher?(%{current_tenant_id: tenant_id}) when not is_nil(tenant_id),
    do: Alternera.Licensing.feature_enabled?(:multi_tenant)

  defp tenant_switcher?(_user), do: false

  # The sections More holds at some width; More is marked active on them.
  defp more_sections, do: [:migrations, :systems, :resources, :specs, :observatory]

  attr :current_user, :map, required: true
  attr :current_scope, :map, default: nil

  # The avatar menu: who is signed in, the theme and Sign out.
  defp user_menu(assigns) do
    ~H"""
    <.actions_menu
      id="header-user-menu"
      palette_scope=""
      width="w-60"
      trigger_id="header-user-button"
      trigger_class="alternera-nav-link alternera-nav-icon"
    >
      <:trigger>
        <span class="alternera-header-avatar" aria-hidden="true">
          {user_initials(@current_user)}
        </span>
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
        guest_initials(name)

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

  attr :picker, :map, required: true, doc: "`%{environments, current}`"
  attr :current_uri, :string, default: nil

  @doc """
  The header's environment picker (`AlterneraWeb.EnvironmentPicker`):
  the environment this tab looks at, as the `environment` URL parameter.
  Its menu is `fixed`: the hook places it under the trigger and keeps it
  on the screen, which an `absolute right-0` panel would leave on a phone,
  where the picker sits near the middle of the bar.
  Each choice navigates to the current page with the parameter set (Any
  drops it); Live is the default environment, `none`.
  """
  def environment_picker(assigns) do
    assigns =
      assign(
        assigns,
        :chosen,
        Enum.find(assigns.picker.environments, &(&1.id == assigns.picker.current))
      )

    ~H"""
    <.actions_menu
      id="environment-picker"
      palette_scope="Environment"
      class="relative min-w-0"
      fixed
      trigger_class="alternera-header-context-btn gap-1.5"
    >
      <:trigger>
        <span
          class="w-2.5 h-2.5 rounded-full shrink-0 border border-gray-400 dark:border-gray-500"
          style={"background-color: #{picker_colour(@chosen, @picker.current)}"}
          aria-hidden="true"
        ></span>
        <span class="sr-only">Environment:</span>
        <span
          id="environment-picker-current"
          class="sr-only sm:not-sr-only sm:inline-block sm:whitespace-nowrap sm:max-w-32 sm:truncate"
        >
          {picker_label(@chosen, @picker.current)}
        </span>
        <.icon name="hero-chevron-down" class="w-3.5 h-3.5" />
      </:trigger>
      <:group>
        <.link
          id="environment-picker-any"
          navigate={environment_href(@current_uri, nil)}
          class="alternera-menu-item"
          aria-current={is_nil(@picker.current) && "true"}
        >
          Any environment
        </.link>
        <.link
          :for={environment <- @picker.environments}
          id={"environment-picker-#{environment.id}"}
          navigate={environment_href(@current_uri, environment.id)}
          class="alternera-menu-item"
          aria-current={@picker.current == environment.id && "true"}
          title={environment.source == :saves && "Follows saves: runs what is saved"}
        >
          <span class="inline-flex items-center gap-1.5">
            <span
              class="w-2.5 h-2.5 rounded-full shrink-0"
              style={"background-color: #{environment.color || "#6B7280"}"}
              aria-hidden="true"
            ></span>
            {environment.name}
            <span
              :if={environment.source == :saves}
              class="text-xs text-gray-500 dark:text-gray-300"
            >
              saves
            </span>
          </span>
        </.link>
        <.link
          id="environment-picker-none"
          navigate={environment_href(@current_uri, AlterneraWeb.EnvironmentPicker.none())}
          class="alternera-menu-item"
          aria-current={@picker.current == AlterneraWeb.EnvironmentPicker.none() && "true"}
          title="Requests in no environment"
        >
          Live (default)
        </.link>
      </:group>
    </.actions_menu>
    """
  end

  defp picker_label(nil, "none"), do: "Live"
  defp picker_label(nil, _current), do: "Any"
  defp picker_label(environment, _current), do: environment.name

  defp picker_colour(%{color: color}, _current) when is_binary(color), do: color
  defp picker_colour(_environment, _current), do: "transparent"

  # The current page with `environment` set to `value`, or dropped for nil.
  defp environment_href(current_uri, value) do
    uri = URI.parse(current_uri || "/")

    query =
      (uri.query || "")
      |> URI.query_decoder()
      |> Enum.reject(fn {key, _value} -> key == "environment" end)
      |> then(&if(value, do: &1 ++ [{"environment", value}], else: &1))

    path = uri.path || "/"
    if query == [], do: path, else: path <> "?" <> URI.encode_query(query)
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

  # One palette entry per page of the user guide. The palette scans the
  # page's visible links (offsetParent != null) and skips its own element,
  # so the list lives in the layout, laid out but clipped away (sr-only), and
  # is hidden from assistive tech and the tab order — it exists only for the
  # scanner. Static per build and edition: UserDocs is compiled, and the
  # Free edition leaves out the pages it does not show. Two pages with one
  # title (the Tenant settings guide and its Reference table) say their
  # section, so each entry names one page.
  defp docs_palette_entries(assigns) do
    sections = AlterneraWeb.UserDocs.sections(AlterneraWeb.UserDocs.edition())
    shared = sections |> Enum.flat_map(fn {_section, pages} -> pages end) |> shared_titles()

    pages =
      for {section, pages} <- sections, page <- pages do
        label =
          if MapSet.member?(shared, page.title),
            do: "#{page.title} (#{section})",
            else: page.title

        %{slug: page.slug, label: label}
      end

    assigns = assign(assigns, :pages, pages)

    ~H"""
    <ul
      id="docs-palette-entries"
      data-palette-section="Docs"
      data-palette-global
      class="sr-only"
      aria-hidden="true"
    >
      <li :for={page <- @pages}>
        <.link navigate={~p"/docs/#{page.slug}"} tabindex="-1" data-palette-order="900">
          Docs: {page.label}
        </.link>
      </li>
    </ul>
    """
  end

  defp shared_titles(pages) do
    pages
    |> Enum.frequencies_by(& &1.title)
    |> Enum.flat_map(fn {title, count} -> if(count > 1, do: [title], else: []) end)
    |> MapSet.new()
  end

  @doc """
  The frame of a guest's pages (plan 072 phase 9): the name, the guest's
  own sections, and their menu. A guest has no tenant switcher, no search
  and none of the member sections; what each page shows comes from the
  person's parts.
  """
  attr :flash, :map, required: true
  attr :person, :map, default: nil, doc: "the guest's person in People"
  attr :current_user, :map, default: nil, doc: "the guest's user, who sets their own picture"
  attr :active, :atom, default: :home
  attr :tenants, :list, default: [], doc: "the tenants the user is a guest in"
  attr :tenant_id, :string, default: nil, doc: "the one shown"
  attr :clients, :list, default: [], doc: "the clients whose keys the guest handles"
  slot :inner_block, required: true

  def guest(assigns) do
    ~H"""
    <header class="sticky top-0 z-40 flex items-center gap-4 px-4 sm:px-6 lg:px-8 h-14 bg-white dark:bg-gray-800 border-b border-gray-200 dark:border-gray-700">
      <.link navigate="/guest" class="flex items-center gap-2 shrink-0" aria-label="Alternera">
        <img src="/images/alternera-logo.svg" class="w-7 h-7" alt="" />
        <span class="font-semibold text-gray-900 dark:text-white">Alternera</span>
      </.link>
      <nav class="flex items-center gap-1" aria-label="Your view">
        <.link
          navigate="/guest"
          class={["alternera-tab px-3 py-2", @active == :home && "alternera-tab-active"]}
          aria-current={@active == :home && "page"}
        >
          Home
        </.link>
        <.link
          :if={@clients != []}
          navigate={clients_href(@clients)}
          id="guest-nav-clients"
          class={["alternera-tab px-3 py-2", @active == :clients && "alternera-tab-active"]}
          aria-current={@active == :clients && "page"}
        >
          Clients
        </.link>
        <.link
          navigate="/guest/requests"
          id="guest-nav-requests"
          class={["alternera-tab px-3 py-2", @active == :requests && "alternera-tab-active"]}
          aria-current={@active == :requests && "page"}
        >
          Requests
        </.link>
      </nav>
      <span class="grow"></span>
      <.actions_menu
        :if={@person}
        id="guest-menu"
        palette_scope="You"
        trigger_class="flex items-center gap-2 text-sm text-gray-800 dark:text-gray-100"
      >
        <:trigger>
          <.alternera_avatar for={@person} />
          {@person.name}
          <.icon name="hero-chevron-down" class="w-3.5 h-3.5" />
        </:trigger>
        <:group :if={length(@tenants) > 1}>
          <.link
            :for={tenant <- @tenants}
            navigate={"/guest?tenant=#{tenant.id}"}
            class="alternera-menu-item"
            id={"guest-tenant-#{tenant.id}"}
            aria-current={tenant.id == @tenant_id && "true"}
          >
            {if tenant.id == @tenant_id, do: "✓ ", else: ""}{tenant.name}
          </.link>
        </:group>
        <:group>
          <button
            :if={@current_user}
            type="button"
            class="alternera-menu-item"
            id="guest-menu-picture"
            phx-click={JS.push("open", target: "#guest-picture-setting")}
          >
            My picture
          </button>
          <.link
            navigate="/guest/mail"
            class="alternera-menu-item"
            id="guest-menu-mail"
            aria-current={@active == :mail && "page"}
          >
            What I am sent by mail
          </.link>
          <.link
            navigate="/guest/sign-in"
            class="alternera-menu-item"
            id="guest-menu-sign-in"
            aria-current={@active == :sign_in && "page"}
          >
            How I sign in
          </.link>
          <.link href="/sign-out" method="delete" class="alternera-menu-item" id="guest-sign-out">
            Sign out
          </.link>
        </:group>
      </.actions_menu>
    </header>
    <main class="px-4 sm:px-6 lg:px-8 py-6 max-w-5xl mx-auto">
      {render_slot(@inner_block)}
    </main>
    <.live_component
      :if={@person && @current_user}
      module={AlterneraWeb.Components.PictureSetting}
      id="guest-picture-setting"
      record={@person}
      actor={@current_user}
    />
    <.flash_group flash={@flash} />
    """
  end

  defp clients_href([client]), do: "/guest/clients/#{client.id}"
  defp clients_href(_clients), do: "/guest#guest-clients"

  defp guest_initials(name) do
    case String.split(name) do
      [one] -> one |> String.slice(0, 2) |> String.upcase()
      words -> words |> Enum.take(2) |> Enum.map_join(&String.first/1) |> String.upcase()
    end
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <%!-- Notifications show as toasts. A message put with `put_flash`
          before a redirect or a navigation reaches the new page only as
          @flash: it is written here as data, and the Notification hook
          (#notification-container, assets/js/app.js) shows it as a toast
          when the page mounts and then clears it. --%>
    <div id={@id} class="hidden">
      <span
        :for={{kind, message} <- @flash}
        :if={kind in ["info", "warning", "error"] and is_binary(message)}
        data-flash-kind={kind}
        data-flash-message={message}
      />
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div
      id="theme-toggle"
      class="card relative flex flex-row items-center border-2 border-base-300 bg-base-300 rounded-full"
    >
      <div class="absolute w-1/3 h-full rounded-full border-1 border-base-200 bg-base-100 brightness-200 left-2/3 [[data-theme-mode=manual][data-theme=light]_&]:left-0 [[data-theme-mode=manual][data-theme=dark]_&]:left-1/3 [[data-theme-mode=system]_&]:left-2/3 transition-[left]" />

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
        title="Light theme"
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
        title="Dark theme"
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
        title="System theme (follows OS setting)"
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>
    </div>
    """
  end

  @doc """
  Renders a tenant switcher dropdown in the navigation.

  Supports per-tab tenant selection by using URL parameters instead of
  global database updates. Each browser tab can have its own tenant context.
  """
  attr :current_user, :map, required: true
  attr :current_uri, :string, default: nil
  attr :user_tenants, :any, default: :not_loaded

  attr :default_tenant_id, :string,
    default: nil,
    doc:
      "the user's stored default tenant; nil when unknown (dead render), which makes the footer offer the action unconditionally"

  def tenant_switcher(assigns) do
    assigns =
      assigns
      |> ensure_user_tenants()
      |> assign_current_tenant()
      |> assign_selectable_tenants()

    ~H"""
    <%!--
      phx-update="ignore" prevents LiveView from re-rendering the tenant switcher
      after mount. This means mid-session tenant membership changes (gaining or
      losing access to a tenant) won't appear until the user reloads the page.
      This is an intentional trade-off: tenant changes are rare, and the ignore
      is needed to let Alpine manage open/close state without LiveView resetting
      it on every render. The tenant list is pre-loaded at mount time so the
      initial render is always correct. Workaround: reload the page to pick up
      any membership changes.
    --%>
    <div
      data-palette-section="Actions"
      class="relative min-w-0"
      phx-update="ignore"
      id="tenant-switcher"
      phx-hook="TenantSwitcher"
      x-data="tenantSwitcher"
      x-on:keydown="handleKey"
    >
      <button
        x-on:click="toggle"
        type="button"
        id="tenant-switcher-button"
        aria-label="Change tenant"
        data-focus-target="#tenant-switcher-button"
        data-palette-order="998"
        class="alternera-header-context-btn"
      >
        <.icon name="hero-building-office" class="w-4 h-4 sm:hidden" />
        <span class="sr-only sm:not-sr-only sm:inline-block sm:whitespace-nowrap sm:max-w-32 sm:truncate">
          {if @current_tenant, do: @current_tenant.name, else: "Select Tenant"}
        </span>
        <.icon name="hero-chevron-down" class="w-3.5 h-3.5 ml-1" />
      </button>

      <div
        x-show="open"
        x-on:click.away="close"
        x-transition:enter="transition ease-out duration-100"
        x-transition:enter-start="transform opacity-0 scale-95"
        x-transition:enter-end="transform opacity-100 scale-100"
        x-transition:leave="transition ease-in duration-75"
        x-transition:leave-start="transform opacity-100 scale-100"
        x-transition:leave-end="transform opacity-0 scale-95"
        style="display: none;"
        class="absolute left-0 sm:left-auto sm:right-0 top-full z-50 mt-1 w-56 min-w-[200px] rounded-md bg-white dark:bg-gray-800 border border-gray-300 dark:border-gray-700 shadow-lg ring-1 ring-black ring-opacity-5 focus:outline-none"
      >
        <div class="py-1">
          <%= if @selectable_tenants == [] do %>
            <div class="px-4 py-2 text-sm text-gray-500 dark:text-gray-300">
              No tenants available
            </div>
          <% else %>
            <%= for {membership, i} <- Enum.with_index(@selectable_tenants) do %>
              <div
                data-tenant-item="true"
                data-tenant-index={i}
                x-bind:style="rowOutline"
              >
                <%!-- The dropdown is phx-update="ignore", so these hrefs are
                      fixed at mount and would carry a URL the user has long
                      navigated away from. data-tenant-switch rebuilds the
                      target from the live URL at click time (live_link_urls.js);
                      the rendered href stays as the no-JS fallback. --%>
                <%!-- Anchor written out rather than `<.link navigate=>`: that
                      routes class and data-tenant-switch through the single
                      `{@rest}` spread, which cannot be diffed apart from the
                      href, so both were re-sent on every URL patch. --%>
                <a
                  href={@tenant_switch_paths[membership.tenant_id]}
                  data-phx-link="redirect"
                  data-phx-link-state="push"
                  data-tenant-switch={membership.tenant_id}
                  class={[
                    "block px-4 py-2 text-sm",
                    if(membership.tenant_id == @current_user.current_tenant_id,
                      do: "bg-gray-100 dark:bg-gray-700 text-gray-900 dark:text-white font-semibold",
                      else: "text-gray-700 dark:text-gray-300 hover:bg-gray-50 dark:hover:bg-gray-700"
                    )
                  ]}
                >
                  <div class="flex items-center justify-between">
                    <span>{membership.tenant.name}</span>
                    <%= if membership.tenant_id == @current_user.current_tenant_id do %>
                      <.icon name="hero-check" class="w-4 h-4 text-green-600 dark:text-green-400" />
                    <% end %>
                  </div>
                  <div class="text-xs text-gray-600 dark:text-gray-300 mt-1">
                    Role: {format_role(membership.role)}
                  </div>
                </a>
              </div>
            <% end %>
          <% end %>
        </div>

        <%= if @offer_default_action? do %>
          <div class="border-t border-gray-200 dark:border-gray-700 py-1">
            <%= if @current_tenant_is_default? do %>
              <div class="flex items-center gap-1.5 px-4 py-2 text-xs text-gray-500 dark:text-gray-400">
                <.icon name="hero-star-solid" class="w-3.5 h-3.5 text-amber-500 dark:text-amber-400" />
                <span>Your default tenant</span>
              </div>
            <% else %>
              <%!-- A real form, not a link. The row links above only set
                    ?tenant_id= for this browser tab; this one asks the server
                    to change the user's stored default, so it writes and must
                    not be reachable by navigation. The submit is a native full
                    page load, which is what we want: it is the only thing that
                    re-renders this phx-update="ignore" dropdown with the new
                    marker. The controller redirects back to the referer with
                    its query string intact, so the tab keeps looking at the
                    same tenant.

                    Not `<.link method="post">`: that anchor needs JavaScript,
                    and phoenix_html binds `click` only — a middle-click or
                    "open in new tab" would issue a plain GET, which this route
                    no longer serves. (The navbar's sign-out link gets away
                    with it because AshAuthentication registers a real GET
                    /sign-out beside the DELETE; there is no such companion
                    here.) `<.link>` would also route class, id and aria-label
                    through the single `{@rest}` global, which cannot be diffed
                    apart — the same reason the row anchors above are written
                    out literally. This subtree re-renders on every URL patch:
                    `tenant_switcher/1` takes `current_uri`, and its
                    `assign_new(:current_tenant, …)` force-assigns on every
                    invocation because a function component gets a fresh
                    assigns map. So keep the long class string a static.

                    It must stay a SIBLING of the row anchors: nested inside
                    one, `closest` in live_link_urls.js would resolve to the
                    outer link. `contents` keeps the button laid out exactly
                    where the anchor was, and leaves the wrapper below as the
                    box the focus outline is drawn on. --%>
              <%!-- data-tenant-item puts this in the same roving index as the
                    tenant rows, so ArrowDown walks off the last row onto it
                    and Enter submits. It is the last item, hence the row count
                    as its index — the rows above are `Enum.with_index`ed from
                    0. The other branch of this `if` is a non-interactive
                    label, so it deliberately carries no marker and the index
                    then stops at the last row. The style expression has to
                    match the rows' character for character. --%>
              <div
                data-tenant-item="true"
                data-tenant-index={length(@selectable_tenants)}
                x-bind:style="rowOutline"
              >
                <form
                  action={~p"/switch-tenant/#{@current_tenant.id}"}
                  method="post"
                  class="contents"
                >
                  <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
                  <button
                    id="tenant-switcher-set-default"
                    type="submit"
                    aria-label={"Make #{@current_tenant.name} my default tenant"}
                    class="w-full flex items-center gap-1.5 px-4 py-2 text-xs text-left text-gray-600 dark:text-gray-300 hover:bg-gray-50 dark:hover:bg-gray-700"
                  >
                    <.icon name="hero-star" class="w-3.5 h-3.5" />
                    <span>Make this my default</span>
                  </button>
                </form>
              </div>
            <% end %>
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  # Load the user's tenants and current tenant info.
  # :not_loaded means the parent didn't pre-load — fall back to DB query.
  # An explicit [] means genuinely no tenants (already loaded).
  # This fallback is a safety net, not a normal path: LiveUserAuth.on_mount/4
  # assigns :user_tenants on every render, disconnected included. It fires
  # when an authenticated <Layouts.app> call site forgot
  # `user_tenants={@user_tenants}` — which nothing else makes fail loudly,
  # hence TenantSwitcherQueryCountTest.
  #
  # It is deliberately UNCAPPED where on_mount's list is capped on the Free
  # tier, because it cannot distinguish "capped away" from "not there"; a
  # forgotten attr therefore over-lists rather than hiding a tenant. The
  # difference is unobservable today — the call site in app/1 only renders this
  # component when :multi_tenant is on, which is the same flag the cap reads.
  defp ensure_user_tenants(assigns) do
    if assigns.user_tenants == :not_loaded do
      Logger.debug(
        "tenant_switcher: user_tenants not pre-loaded for user #{assigns.current_user.id} — falling back to synchronous DB query (expected on HTTP render)"
      )

      assign(assigns, :user_tenants, load_user_tenants(assigns.current_user))
    else
      assigns
    end
  end

  defp load_user_tenants(user) do
    user_id = user.id

    query =
      Alternera.Accounts.UserTenantMembership
      |> Ash.Query.for_read(:enabled_for_user, %{user_id: user_id})
      |> Ash.Query.select([:id, :tenant_id, :role, :disabled])
      |> Ash.Query.load(
        tenant: Ash.Query.select(Alternera.Accounts.Tenant, [:id, :name, :disabled])
      )

    case Ash.read(query, actor: user) do
      {:ok, memberships} ->
        memberships

      {:error, error} ->
        Logger.warning("Failed to load tenant memberships for user #{user_id}: #{inspect(error)}")

        []
    end
  end

  defp assign_current_tenant(assigns) do
    assign_new(assigns, :current_tenant, fn assigns ->
      Enum.find_value(assigns.user_tenants, fn membership ->
        if membership.tenant_id == assigns.current_user.current_tenant_id do
          membership.tenant
        end
      end)
    end)
  end

  defp assign_selectable_tenants(assigns) do
    selectable = selectable_tenants(assigns[:user_tenants] || [])

    # Compute tenant switch paths from current URI so they reflect latest URL params
    current_uri = assigns[:current_uri] || "/"

    assigns
    |> assign(:selectable_tenants, selectable)
    |> assign(:offer_default_action?, offer_default_action?(assigns[:current_tenant], selectable))
    |> assign(
      :current_tenant_is_default?,
      current_tenant_is_default?(assigns[:default_tenant_id], assigns[:current_tenant])
    )
    |> assign(
      :tenant_switch_paths,
      Enum.into(selectable, %{}, fn membership ->
        {membership.tenant_id, UrlHelpers.tenant_switch_path(current_uri, membership.tenant_id)}
      end)
    )
  end

  # Disabled tenants are neither listed nor selectable in the switcher,
  # even for members. The button label still resolves from the full
  # membership list, so a user parked on a tenant that was disabled
  # mid-session still sees its name.
  # A disabled MEMBERSHIP is filtered too: the loaders above already
  # exclude it, and this keeps a list built elsewhere from listing it.
  defp selectable_tenants(user_tenants) do
    Enum.filter(user_tenants, fn m ->
      not is_nil(m.tenant) and not m.tenant.disabled and
        Map.get(m, :disabled) != true
    end)
  end

  # The footer only offers a tenant the switch controller would actually
  # accept: a disabled tenant still resolves for the button label (see
  # above) but would come back as a flashed refusal.
  defp offer_default_action?(nil, _selectable), do: false

  defp offer_default_action?(tenant, selectable),
    do: Enum.any?(selectable, &(&1.tenant_id == tenant.id))

  # nil default_tenant_id means "unknown", not "not the default" — the
  # action is then always offered, and setting it again is idempotent.
  defp current_tenant_is_default?(nil, _tenant), do: false
  defp current_tenant_is_default?(_default_id, nil), do: false
  defp current_tenant_is_default?(default_id, tenant), do: tenant.id == default_id

  defp notification_icon(:error), do: "hero-exclamation-circle"
  defp notification_icon(:warning), do: "hero-exclamation-triangle"
  defp notification_icon(:info), do: "hero-information-circle"
  defp notification_icon(_), do: "hero-bell"

  @doc """
  A new version was deployed while this tab was open — see
  `AlterneraWeb.StaticVersion`. Offered, not forced: the next navigation
  reloads anyway, and a reload now would lose what is on screen.
  """
  def new_version_strip(assigns) do
    ~H"""
    <div
      id="new-version-strip"
      class="px-4 py-2 flex flex-wrap items-center gap-x-2 gap-y-1 text-sm border-b border-l-4 bg-white dark:bg-gray-900/60 border-gray-200 dark:border-gray-700 border-l-blue-500 text-gray-700 dark:text-gray-300"
      role="status"
    >
      <.icon
        name="hero-arrow-path"
        class={["w-4 h-4 flex-shrink-0", AlterneraWeb.Components.Callout.accent(:info)]}
      />
      <span class={["font-medium", AlterneraWeb.Components.Callout.accent(:info)]}>
        A new version of the app is available
      </span>
      <span>
        — reload to use it. Moving to another page loads it too.
      </span>
      <button
        type="button"
        phx-click={JS.dispatch("rp:reload")}
        class="alternera-btn alternera-btn-secondary alternera-btn-xs ml-auto"
      >
        Reload
      </button>
    </div>
    """
  end

  # The folded page-link menu below lg (see the Menu button in app/1).
  defp toggle_main_nav do
    JS.toggle_attribute({"data-open", "true"}, to: "#main-nav-links")
    |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "#main-nav-toggle")
  end

  defp close_main_nav do
    JS.remove_attribute("data-open", to: "#main-nav-links")
    |> JS.set_attribute({"aria-expanded", "false"}, to: "#main-nav-toggle")
  end

  # Escape on a link of the open menu: LiveView runs only the focused
  # element's own keydown binding, not the window one on the nav, and the
  # link is about to be hidden, so focus goes back to the Menu button. From
  # lg the button is hidden and the focus stays on the link.
  defp close_main_nav_from_link do
    close_main_nav() |> JS.focus(to: "#main-nav-toggle")
  end

  @doc "How many pending notifications the banner shows at once; the rest wait behind an overflow line."
  def persistent_banner_cap, do: 3

  @doc """
  The label a membership role is shown under everywhere in the UI.

  `:super_admin` is not a membership role — no `UserTenantMembership` carries
  it — but an API key's role may be, and the key lists render through here.
  """
  def format_role(:super_admin), do: "Super Admin"
  def format_role(:tenant_admin), do: "Administrator"
  def format_role(:developer), do: "Developer"
  def format_role(:log_viewer), do: "Log Viewer"
  def format_role(:client), do: "Client"
  def format_role(role), do: Phoenix.Naming.humanize(to_string(role))

  @doc """
  Renders a navigation link for the main navbar.
  """
  attr :navigate, :string, required: true
  attr :active, :boolean, default: false
  attr :icon, :string, required: true
  attr :label, :string, required: true
  attr :shortcut, :string, default: nil
  attr :id, :string, default: nil
  attr :count, :integer, default: nil, doc: "A count shown after the label when above 0."
  attr :count_label, :string, default: nil

  attr :in_menu, :boolean,
    default: false,
    doc: """
    A row of one of the header's menus (More, the bell, the avatar menu)
    rather than a link in the bar: an `alternera-menu-item` with its icon.
    """

  attr :palette, :boolean,
    default: true,
    doc: """
    Whether the command palette lists the link. More's rows are copies of
    links the bar holds, which the palette lists already.
    """

  attr :compact, :boolean,
    default: false,
    doc: """
    A link of the bar's right-hand group (Settings, Admin): its icon below
    xl, its name from xl, where the bar has room for it.
    """

  attr :class, :string, default: nil, doc: "breakpoint visibility"

  # The anchor is written out rather than routed through `<.link navigate=>` on
  # purpose. `link/1` declares everything except href as `attr :rest, :global`
  # and renders it as a single `{@rest}` attribute spread, which LiveView cannot
  # diff apart: the href changes on every URL patch, so class, title and
  # data-shortcut were re-sent with it every time — about half of each patch
  # diff, for bytes that never change. Spelled out here, only the href moves.
  # data-phx-link/-state are what `link/1` emits for live navigation.
  #
  # In the bar a link is its name alone; its icon shows only below lg, where
  # the row is the folded menu. During a live navigation (>200ms) the icon
  # cross-fades into a spinner (LiveView puts phx-click-loading on the link);
  # in the bar the top loading bar says the same.
  def nav_link(assigns) do
    ~H"""
    <a
      id={@id}
      href={@navigate}
      data-phx-link="redirect"
      data-phx-link-state="push"
      data-shortcut={@shortcut}
      data-palette-section={@in_menu && @palette && "Navigation"}
      data-palette-exclude={!@palette}
      phx-keydown={!@in_menu && close_main_nav_from_link()}
      phx-key={!@in_menu && "Escape"}
      class={[
        if(@in_menu, do: "alternera-menu-item", else: "alternera-nav-link"),
        @compact && "alternera-nav-compact",
        @active && !@in_menu && "alternera-nav-link-active",
        @class
      ]}
      aria-current={@active && "page"}
      title={!@in_menu && @label}
    >
      <span class={[
        "relative inline-flex shrink-0",
        if(@compact, do: "w-5 h-5 xl:hidden", else: "w-4 h-4"),
        !@in_menu && !@compact && "lg:hidden"
      ]}>
        <.icon name={@icon} class="delayed-spinner-original w-full h-full" />
        <.icon
          name="hero-arrow-path"
          class="delayed-spinner absolute inset-0 w-full h-full animate-spin"
        />
      </span>
      <span class={
        if(@compact,
          do: "sr-only xl:not-sr-only",
          else: ["ml-2", !@in_menu && "lg:ml-0"]
        )
      }>
        {@label}
      </span>
      <span
        :if={@count && @count > 0}
        id={@id && "#{@id}-count"}
        class={if(@in_menu, do: "alternera-count ml-auto", else: "alternera-nav-count")}
        title={"#{@count} #{@count_label}"}
      >
        {@count}<span :if={@count_label} class="sr-only">{" #{@count_label}"}</span>
      </span>
    </a>
    """
  end
end
