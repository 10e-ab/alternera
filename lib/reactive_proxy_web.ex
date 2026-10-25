defmodule ReactiveProxyWeb do
  @moduledoc """
  The entrypoint for defining your web interface, such
  as controllers, components, channels, and so on.

  This can be used in your application as:

      use ReactiveProxyWeb, :controller
      use ReactiveProxyWeb, :html

  The definitions below will be executed for every controller,
  component, etc, so keep them short and clean, focused
  on imports, uses and aliases.

  Do NOT define functions inside the quoted expressions
  below. Instead, define additional modules and import
  those modules here.

  `ReactiveProxyWeb.*` is a boundary that may use the core
  (`ReactiveProxy`) and not the other way round; see `ReactiveProxy`.
  """

  use Boundary, deps: [ReactiveProxy], exports: :all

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

      use Gettext, backend: ReactiveProxyWeb.Gettext

      import Plug.Conn

      unquote(verified_routes())
    end
  end

  def live_view do
    quote do
      use Phoenix.LiveView

      # Safe parameter parsing utilities
      alias ReactiveProxyWeb.SafeParams

      unquote(html_helpers())
    end
  end

  def live_component do
    quote do
      use Phoenix.LiveComponent

      # Safe parameter parsing utilities
      alias ReactiveProxyWeb.SafeParams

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
      use Gettext, backend: ReactiveProxyWeb.Gettext

      # HTML escaping functionality
      import Phoenix.HTML

      # Generated UI components, named one by one rather than pulled in as a
      # set. Every module named here is one that each of the ~60 web modules
      # must wait for before it can start compiling, so the list is the width
      # of the compile's critical path — it earns its length back in wall time.
      import ReactiveProxyWeb.Components.Icon, only: [icon: 1]
      import ReactiveProxyWeb.Components.InputField, only: [input: 1, error: 1]
      import ReactiveProxyWeb.Components.Callout, only: [callout: 1]
      import ReactiveProxyWeb.Components.CopyButton, only: [copy_button: 1, code_block: 1]

      import ReactiveProxyWeb.Components.FilterActions,
        only: [pause_button: 1, refresh_button: 1, clear_filters_button: 1]

      import ReactiveProxyWeb.Components.ActionsMenu, only: [actions_menu: 1, popover_panel: 1]

      import ReactiveProxyWeb.Components.Disclosure,
        only: [disclosure_chevron: 1, collapse_toggle: 1]

      # This project's own component set, which the generated bundle used to
      # pull in on its way past.
      import ReactiveProxyWeb.ReactiveCoreComponents
      # Variable input with autocomplete
      # Reusable custom components
      import ReactiveProxyWeb.ReactiveStatCard
      import ReactiveProxyWeb.ReactiveButton
      import ReactiveProxyWeb.StatisticsPanel
      import ReactiveProxyWeb.Components.ReactiveExpandableTable
      import ReactiveProxyWeb.Filters.ReactiveFilterTextInput
      import ReactiveProxyWeb.Filters.ReactiveFilterSelect
      import ReactiveProxyWeb.Filters.RangeSelect
      import ReactiveProxyWeb.Filters.ReactiveFilterActionBar
      import ReactiveProxyWeb.Filters.ReactiveFilterPanel
      # Contextual help links into the user guide (/docs)
      import ReactiveProxyWeb.Components.HelpLink, only: [help_link: 1]
      # Formatting helpers
      import ReactiveProxyWeb.CoreComponents,
        only: [format_integer: 1, no_active_ca_banner: 1, recovered_badge: 1]

      # Common modules used in templates
      alias Phoenix.LiveView.JS
      alias ReactiveProxyWeb.DiffHelper
      alias ReactiveProxyWeb.Layouts
      alias ReactiveProxyWeb.ProxyMonitor.FilterHelpers

      # Routes generation with the ~p sigil
      unquote(verified_routes())
    end
  end

  def verified_routes do
    quote do
      use Phoenix.VerifiedRoutes,
        endpoint: ReactiveProxyWeb.Endpoint,
        router: ReactiveProxyWeb.Router,
        statics: ReactiveProxyWeb.static_paths()
    end
  end

  @doc """
  When used, dispatch to the appropriate controller/live_view/etc.
  """
  defmacro __using__(which) when is_atom(which) do
    apply(__MODULE__, which, [])
  end
end
