defmodule ReactiveProxyWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use ReactiveProxyWeb, :html
  require Ash.Query

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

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

  slot :inner_block, required: true

  def app(assigns) do
    # Extract query params from current_uri and preserve them across navigation
    # Each page is responsible for maintaining its own current_uri with all relevant params
    assigns =
      if assigns[:current_uri] do
        uri = URI.parse(assigns.current_uri)
        query_string = if uri.query, do: "?" <> uri.query, else: ""
        current_path = uri.path || "/"

        # Apply the same query params to all pages - each LiveView will maintain
        # its own current_uri with the params it wants to preserve
        assigns
        |> assign(:monitor_query, query_string)
        |> assign(:search_query, query_string)
        |> assign(:mocks_query, query_string)
        |> assign(:rules_query, query_string)
        |> assign(:settings_query, query_string)
        |> assign(:admin_query, query_string)
        |> assign(:tenant_query, query_string)
        |> assign(:current_path, current_path)
      else
        assigns
        |> assign_new(:monitor_query, fn -> "" end)
        |> assign_new(:search_query, fn -> "" end)
        |> assign_new(:mocks_query, fn -> "" end)
        |> assign_new(:rules_query, fn -> "" end)
        |> assign_new(:settings_query, fn -> "" end)
        |> assign_new(:admin_query, fn -> "" end)
        |> assign_new(:tenant_query, fn -> "" end)
        |> assign_new(:current_path, fn -> "/" end)
      end

    ~H"""
    <header class="navbar px-4 sm:px-6 lg:px-8 bg-white dark:bg-gray-800 border-b border-gray-200 dark:border-gray-700">
      <div class="flex-1">
        <.link navigate="/" class="flex-1 flex w-fit items-center gap-2">
          <.icon name="hero-signal" class="w-8 h-8 text-blue-600" />
          <span class="text-lg font-bold text-gray-900 dark:text-white">Reactive Proxy</span>
        </.link>
      </div>
      
    <!-- Navigation -->
      <div class="flex-none">
        <ul class="flex flex-column px-1 space-x-4 items-center">
          <%= if @current_user && @current_user.current_tenant_id do %>
            <li>
              <.tenant_switcher current_user={@current_user} />
            </li>
          <% end %>
          <li>
            <.link
              navigate={"/monitor" <> @monitor_query}
              class={[
                "px-3 py-2 rounded-md text-sm font-medium",
                String.starts_with?(@current_path, "/monitor") &&
                  "bg-blue-100 text-blue-700 dark:bg-blue-900 dark:text-blue-200",
                !String.starts_with?(@current_path, "/monitor") &&
                  "text-gray-700 hover:text-gray-900 hover:bg-gray-100 dark:text-gray-300 dark:hover:text-white dark:hover:bg-gray-700"
              ]}
            >
              <.icon name="hero-chart-bar" class="w-4 h-4 inline-block mr-1" /> Live monitor
              <kbd class="ml-2 px-1.5 py-0.5 text-xs border border-gray-300 dark:border-gray-600 rounded bg-gray-50 dark:bg-gray-800">
                l
              </kbd>
            </.link>
          </li>
          <li>
            <.link
              navigate={"/search" <> @search_query}
              class={[
                "px-3 py-2 rounded-md text-sm font-medium",
                String.starts_with?(@current_path, "/search") &&
                  "bg-blue-100 text-blue-700 dark:bg-blue-900 dark:text-blue-200",
                !String.starts_with?(@current_path, "/search") &&
                  "text-gray-700 hover:text-gray-900 hover:bg-gray-100 dark:text-gray-300 dark:hover:text-white dark:hover:bg-gray-700"
              ]}
            >
              <.icon name="hero-magnifying-glass" class="w-4 h-4 inline-block mr-1" /> Search
              <kbd class="ml-2 px-1.5 py-0.5 text-xs border border-gray-300 dark:border-gray-600 rounded bg-gray-50 dark:bg-gray-800">
                s
              </kbd>
            </.link>
          </li>
          <li>
            <.link
              navigate={"/mocks" <> @mocks_query}
              class={[
                "px-3 py-2 rounded-md text-sm font-medium",
                String.starts_with?(@current_path, "/mocks") &&
                  "bg-blue-100 text-blue-700 dark:bg-blue-900 dark:text-blue-200",
                !String.starts_with?(@current_path, "/mocks") &&
                  "text-gray-700 hover:text-gray-900 hover:bg-gray-100 dark:text-gray-300 dark:hover:text-white dark:hover:bg-gray-700"
              ]}
            >
              <.icon name="hero-beaker" class="w-4 h-4 inline-block mr-1" /> Mocks
              <kbd class="ml-2 px-1.5 py-0.5 text-xs border border-gray-300 dark:border-gray-600 rounded bg-gray-50 dark:bg-gray-800">
                m
              </kbd>
            </.link>
          </li>
          <li>
            <.link
              navigate="/tests"
              class={[
                "px-3 py-2 rounded-md text-sm font-medium",
                String.starts_with?(@current_path, "/tests") &&
                  "bg-blue-100 text-blue-700 dark:bg-blue-900 dark:text-blue-200",
                !String.starts_with?(@current_path, "/tests") &&
                  "text-gray-700 hover:text-gray-900 hover:bg-gray-100 dark:text-gray-300 dark:hover:text-white dark:hover:bg-gray-700"
              ]}
            >
              <.icon name="hero-clipboard-document-check" class="w-4 h-4 inline-block mr-1" /> Tests
              <kbd class="ml-2 px-1.5 py-0.5 text-xs border border-gray-300 dark:border-gray-600 rounded bg-gray-50 dark:bg-gray-800">
                t
              </kbd>
            </.link>
          </li>
          <li>
            <.link
              navigate={"/routing-rules" <> @rules_query}
              class={[
                "px-3 py-2 rounded-md text-sm font-medium",
                String.starts_with?(@current_path, "/routing-rules") &&
                  "bg-blue-100 text-blue-700 dark:bg-blue-900 dark:text-blue-200",
                !String.starts_with?(@current_path, "/routing-rules") &&
                  "text-gray-700 hover:text-gray-900 hover:bg-gray-100 dark:text-gray-300 dark:hover:text-white dark:hover:bg-gray-700"
              ]}
            >
              <.icon name="hero-arrow-path" class="w-4 h-4 inline-block mr-1" /> Rules
              <kbd class="ml-2 px-1.5 py-0.5 text-xs border border-gray-300 dark:border-gray-600 rounded bg-gray-50 dark:bg-gray-800">
                r
              </kbd>
            </.link>
          </li>
          <li>
            <.link
              navigate={"/settings" <> @settings_query}
              class={[
                "px-3 py-2 rounded-md text-sm font-medium",
                String.starts_with?(@current_path, "/settings") &&
                  "bg-blue-100 text-blue-700 dark:bg-blue-900 dark:text-blue-200",
                !String.starts_with?(@current_path, "/settings") &&
                  "text-gray-700 hover:text-gray-900 hover:bg-gray-100 dark:text-gray-300 dark:hover:text-white dark:hover:bg-gray-700"
              ]}
            >
              <.icon name="hero-cog-6-tooth" class="w-4 h-4 inline-block mr-1" /> Settings
              <kbd class="ml-2 px-1.5 py-0.5 text-xs border border-gray-300 dark:border-gray-600 rounded bg-gray-50 dark:bg-gray-800">
                p
              </kbd>
            </.link>
          </li>
          <%= if @current_user do %>
            <%= cond do %>
              <% @current_user.is_super_admin -> %>
                <%!-- Super admins always see the Admin link to the main admin panel --%>
                <li>
                  <.link
                    navigate={"/admin" <> @admin_query}
                    class={[
                      "px-3 py-2 rounded-md text-sm font-medium",
                      (String.starts_with?(@current_path, "/admin") ||
                         String.starts_with?(@current_path, "/tenants")) &&
                        "bg-blue-100 text-blue-700 dark:bg-blue-900 dark:text-blue-200",
                      !(String.starts_with?(@current_path, "/admin") ||
                          String.starts_with?(@current_path, "/tenants")) &&
                        "text-gray-700 hover:text-gray-900 hover:bg-gray-100 dark:text-gray-300 dark:hover:text-white dark:hover:bg-gray-700"
                    ]}
                  >
                    <.icon name="hero-shield-check" class="w-4 h-4 inline-block mr-1" /> Admin
                    <kbd class="ml-2 px-1.5 py-0.5 text-xs border border-gray-300 dark:border-gray-600 rounded bg-gray-50 dark:bg-gray-800">
                      a
                    </kbd>
                  </.link>
                </li>
              <% @current_user.current_tenant_id -> %>
                <%!-- Users with a current tenant see Admin link to their tenant page --%>
                <%!-- The tenant page itself will check if they have proper permissions --%>
                <li>
                  <.link
                    navigate={"/tenants/#{@current_user.current_tenant_id}" <> @tenant_query}
                    class={[
                      "px-3 py-2 rounded-md text-sm font-medium",
                      (String.starts_with?(@current_path, "/admin") ||
                         String.starts_with?(@current_path, "/tenants")) &&
                        "bg-blue-100 text-blue-700 dark:bg-blue-900 dark:text-blue-200",
                      !(String.starts_with?(@current_path, "/admin") ||
                          String.starts_with?(@current_path, "/tenants")) &&
                        "text-gray-700 hover:text-gray-900 hover:bg-gray-100 dark:text-gray-300 dark:hover:text-white dark:hover:bg-gray-700"
                    ]}
                  >
                    <.icon name="hero-shield-check" class="w-4 h-4 inline-block mr-1" /> Admin
                    <kbd class="ml-2 px-1.5 py-0.5 text-xs border border-gray-300 dark:border-gray-600 rounded bg-gray-50 dark:bg-gray-800">
                      a
                    </kbd>
                  </.link>
                </li>
              <% true -> %>
                <%!-- No admin link for users without any tenant selected --%>
                <%!-- They need to select a tenant first from the tenant switcher --%>
            <% end %>
          <% end %>
          <%= if @current_scope do %>
            <li>
              <.link
                navigate="/sign-out"
                method="delete"
                class="px-3 py-2 rounded-md text-sm font-medium text-red-600 hover:text-red-700 hover:bg-red-50 dark:text-red-400 dark:hover:text-red-300 dark:hover:bg-red-900/20"
              >
                <.icon name="hero-arrow-right-on-rectangle" class="w-4 h-4 inline-block mr-1" />
                Sign Out
              </.link>
            </li>
          <% end %>
        </ul>
      </div>
    </header>

    <main class="px-4 py-6 sm:px-6 lg:px-8">
      <div class="mx-auto max-w-none space-y-4">
        {render_slot(@inner_block)}
      </div>
    </main>

    <.flash_group flash={@flash} />
    <div id="notification-container" phx-hook="Notification"></div>
    """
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
    <div id={@id} aria-live="polite" class="hidden">
      <%!-- All notifications including connection errors are now handled by toast notifications --%>
      <%!-- The NotificationHook handles persistent connection error notifications --%>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class="card relative flex flex-row items-center border-2 border-base-300 bg-base-300 rounded-full">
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
  """
  attr :current_user, :map, required: true

  def tenant_switcher(assigns) do
    # Load the user's tenants and current tenant info
    assigns =
      assigns
      |> assign_new(:user_tenants, fn ->
        user_id = assigns.current_user.id

        query =
          ReactiveProxy.Accounts.UserTenantMembership
          |> Ash.Query.filter(user_id == ^user_id)
          |> Ash.Query.load([:tenant])

        case Ash.read(query, authorize?: false) do
          {:ok, memberships} ->
            memberships

          _ ->
            []
        end
      end)
      |> assign_new(:current_tenant, fn assigns ->
        Enum.find_value(assigns.user_tenants, fn membership ->
          if membership.tenant_id == assigns.current_user.current_tenant_id do
            membership.tenant
          end
        end)
      end)

    ~H"""
    <div class="relative" x-data="{ open: false }" x-init="open = false">
      <button
        @click="open = !open"
        type="button"
        class="flex items-center px-3 py-2 rounded-md text-sm font-medium text-gray-700 hover:text-gray-900 hover:bg-gray-100 dark:text-gray-300 dark:hover:text-white dark:hover:bg-gray-700"
      >
        <.icon name="hero-building-office" class="w-4 h-4 mr-2" />
        <span class="hidden sm:inline">
          {if @current_tenant, do: @current_tenant.name, else: "Select Tenant"}
        </span>
        <.icon name="hero-chevron-down" class="w-4 h-4 ml-1" />
      </button>

      <div
        x-show="open"
        @click.away="open = false"
        x-transition:enter="transition ease-out duration-100"
        x-transition:enter-start="transform opacity-0 scale-95"
        x-transition:enter-end="transform opacity-100 scale-100"
        x-transition:leave="transition ease-in duration-75"
        x-transition:leave-start="transform opacity-100 scale-100"
        x-transition:leave-end="transform opacity-0 scale-95"
        style="display: none;"
        class="absolute right-0 z-50 mt-2 w-56 origin-top-right rounded-md bg-white dark:bg-gray-800 shadow-lg ring-1 ring-black ring-opacity-5 focus:outline-none"
      >
        <div class="py-1">
          <%= if @user_tenants == [] do %>
            <div class="px-4 py-2 text-sm text-gray-500 dark:text-gray-400">
              No tenants available
            </div>
          <% else %>
            <%= for membership <- @user_tenants do %>
              <.link
                href={"/switch-tenant/#{membership.tenant_id}"}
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
                <div class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                  Role: {format_role(membership.role)}
                </div>
              </.link>
            <% end %>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  defp format_role(:tenant_admin), do: "Administrator"
  defp format_role(:test_admin), do: "Test Admin"
  defp format_role(:log_viewer), do: "Log Viewer"
  defp format_role(:proxy_user), do: "Proxy User"
  defp format_role(role), do: Phoenix.Naming.humanize(to_string(role))
end
