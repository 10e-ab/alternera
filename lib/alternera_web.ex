defmodule AlterneraWeb do
  @moduledoc """
  The entrypoint for defining your web interface, such
  as controllers, components, channels, and so on.

  This can be used in your application as:

      use AlterneraWeb, :controller
      use AlterneraWeb, :html

  The definitions below will be executed for every controller,
  component, etc, so keep them short and clean, focused
  on imports, uses and aliases.

  Do NOT define functions inside the quoted expressions
  below. Instead, define additional modules and import
  those modules here.

  `AlterneraWeb.*` is a boundary that may use the core (`Alternera`
  and the boundaries above it) and not the other way round; see
  `Alternera`.
  """

  use Boundary,
    deps: [
      Alternera,
      Alternera.Monitoring.HealthCheck,
      Alternera.Testing.Assertions,
      Alternera.{
        Alerts,
        Assistant,
        CompiledVersionPruner,
        Conformance,
        Download,
        Editing,
        ExportImport,
        Intakes,
        Conversations,
        Landscape,
        Mcp,
        Observatory,
        Pipelines,
        Plugins,
        Proxy,
        ReverseProxy,
        Review,
        SSL,
        Search,
        Specs,
        Telemetry,
        Work,
        Testing,
        Workers
      }
    ],
    exports: :all

  def static_paths, do: ~w(assets fonts images favicon.ico robots.txt)

  @doc """
  Expands the aliases in `ast` as a function body would, so a module named
  only to be called at runtime is a runtime dependency of the caller rather
  than a compile-time one, which is what Phoenix's own `live_session` does
  with its `on_mount`. For router macros that evaluate their options in the
  module body: AshAuthentication's `sign_in_route` builds its `on_mount`
  list there, and naming `LiveUserAuth` in it made the router depend on it
  at compile time, closing a cycle through every page's verified routes.
  """
  defmacro runtime_aliases(ast),
    do: Macro.expand_literals(ast, %{__CALLER__ | function: {:runtime_aliases, 1}})

  def router do
    quote do
      use Phoenix.Router, helpers: false

      # Import common connection and controller functions to use in pipelines
      import Plug.Conn
      import Phoenix.Controller
      import Phoenix.LiveView.Router
    end
  end

  def channel do
    quote do
      use Phoenix.Channel
    end
  end

  def controller do
    quote do
      use Phoenix.Controller, formats: [:html, :json]

      use Gettext, backend: AlterneraWeb.Gettext

      import Plug.Conn

      unquote(verified_routes())
    end
  end

  def live_view do
    quote do
      use Phoenix.LiveView

      # What the page does while the database is away
      @before_compile {AlterneraWeb.OfflineWrap, :live_view}

      # Safe parameter parsing utilities
      alias AlterneraWeb.SafeParams

      unquote(html_helpers())
    end
  end

  def live_component do
    quote do
      use Phoenix.LiveComponent

      @before_compile {AlterneraWeb.OfflineWrap, :live_component}

      # Safe parameter parsing utilities
      alias AlterneraWeb.SafeParams

      unquote(html_helpers())
    end
  end

  def html do
    quote do
      use Phoenix.Component

      # Import convenience functions from controllers
      import Phoenix.Controller,
        only: [get_csrf_token: 0, view_module: 1, view_template: 1]

      # Include general helpers for rendering HTML
      unquote(html_helpers())
    end
  end

  defp html_helpers do
    quote do
      # Translation
      use Gettext, backend: AlterneraWeb.Gettext

      # HTML escaping functionality
      import Phoenix.HTML

      # Generated UI components, named one by one rather than pulled in as a
      # set. Every module named here is one that each of the ~60 web modules
      # must wait for before it can start compiling, so the list is the width
      # of the compile's critical path — it earns its length back in wall time.
      import AlterneraWeb.Components.Icon, only: [icon: 1]
      import AlterneraWeb.Components.InputField, only: [input: 1, error: 1]
      import AlterneraWeb.Components.Callout, only: [callout: 1]
      import AlterneraWeb.Components.ItemLink, only: [item_link: 1]
      import AlterneraWeb.Components.PageHeading, only: [page_heading: 1, page_lede: 1]
      import AlterneraWeb.Components.Avatar, only: [alternera_avatar: 1]
      import AlterneraWeb.Components.CopyButton, only: [copy_button: 1, code_block: 1]
      import AlterneraWeb.Components.ScrollText, only: [scroll_pre: 1]

      import AlterneraWeb.Components.Duration,
        only: [duration_text: 1, format_us: 1, format_us: 2, format_ms: 1, format_ms: 2]

      import AlterneraWeb.Components.FilterActions,
        only: [pause_button: 1, refresh_button: 1, clear_filters_button: 1]

      import AlterneraWeb.Components.ActionsMenu, only: [actions_menu: 1, popover_panel: 1]

      import AlterneraWeb.Components.Disclosure,
        only: [
          disclosure_chevron: 1,
          fold_row: 1,
          settings_fold: 1,
          collapse_toggle: 1,
          section_toggle: 1
        ]

      # This project's own component set, which the generated bundle used to
      # pull in on its way past.
      import AlterneraWeb.AlterneraCoreComponents
      # Variable input with autocomplete
      # Reusable custom components
      import AlterneraWeb.AlterneraStatCard
      import AlterneraWeb.AlterneraButton
      import AlterneraWeb.StatisticsPanel
      import AlterneraWeb.Components.AlterneraExpandableTable
      import AlterneraWeb.Filters.AlterneraFilterTextInput
      import AlterneraWeb.Filters.AlterneraFilterSelect
      import AlterneraWeb.Filters.RangeSelect
      import AlterneraWeb.Filters.AlterneraFilterActionBar
      import AlterneraWeb.Filters.AlterneraFilterPanel
      # Contextual help links into the user guide (/docs)
      import AlterneraWeb.Components.HelpLink, only: [help_link: 1]
      import AlterneraWeb.Components.ListPage
      # Formatting helpers
      import AlterneraWeb.CoreComponents,
        only: [format_integer: 1, no_active_ca_banner: 1, recovered_badge: 1]

      # Common modules used in templates
      alias AlterneraWeb.DiffHelper
      alias AlterneraWeb.Layouts
      alias AlterneraWeb.ProxyMonitor.FilterHelpers
      alias Phoenix.LiveView.JS

      # Routes generation with the ~p sigil
      unquote(verified_routes())
    end
  end

  def verified_routes do
    quote do
      use Phoenix.VerifiedRoutes,
        endpoint: AlterneraWeb.Endpoint,
        router: AlterneraWeb.Router,
        statics: AlterneraWeb.static_paths()
    end
  end

  @doc """
  When used, dispatch to the appropriate controller/live_view/etc.
  """
  defmacro __using__(which) when is_atom(which) do
    apply(__MODULE__, which, [])
  end
end
