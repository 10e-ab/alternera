defmodule AlterneraWeb.OfflineNotice do
  @moduledoc """
  What `AlterneraWeb.OfflineGuard` shows in place of a page, or of a part of
  one, that needs the database while that is away.
  """
  use AlterneraWeb, :html

  alias AlterneraWeb.Components.DatabaseBanner

  # The name and the section of the page at an address, by how it begins: the
  # page itself is not asked, as it was not mounted.
  @pages [
    {"/monitor", "Live", :monitor},
    {"/search", "Search", :search},
    {"/exchanges", "Request", :search},
    {"/replay", "Send request", :search},
    {"/clients", "Client", :settings},
    {"/reverse-sites", "Reverse site", :settings},
    {"/settings", "Settings", :settings},
    {"/import", "Import", :settings},
    {"/export", "Export", :settings},
    {"/admin", "Admin", :admin},
    {"/tenants", "Tenant", :admin},
    {"/users", "User", :admin},
    {"/pipelines", "Pipelines", :pipelines},
    {"/tests", "Tests", :tests},
    {"/migrations", "Migrations", :migrations},
    {"/resources", "Resources", :resources},
    {"/systems", "Systems", :systems},
    {"/people", "People", :systems},
    {"/quantum-readiness", "Quantum readiness", :systems},
    {"/specs", "Specs", :specs},
    {"/work", "Requests", :specs},
    {"/requests", "Requests", :specs},
    {"/documents", "Document", :specs},
    {"/alerts", "Alerts", :alerts},
    {"/observatory", "Observatory", :observatory},
    {"/docs", "Docs", :docs},
    {"/home", "Home", nil}
  ]

  @doc false
  def page(%{offline_notice: true} = assigns, _page), do: notice(assigns)
  def page(_assigns, page), do: page.()

  @doc false
  def component(%{offline_notice: true} = assigns, _component), do: part(assigns)
  def component(_assigns, component), do: component.()

  # In another page: the browser draws that page's frame.
  defp notice(%{socket: %{router: nil}} = assigns), do: part(assigns)

  # `LiveUserAuth` has been run: a page of the members, with their frame.
  defp notice(%{user_tenants: _, current_user: %{}} = assigns) do
    address = assigns.socket.private[:offline_address] || "/"
    {name, section} = named(address)

    assigns =
      assigns |> assign(:name, name) |> assign(:section, section) |> assign(:address, address)

    ~H"""
    <Layouts.app
      page={:list}
      flash={@flash}
      current_user={@current_user}
      current_scope={@current_user}
      current_uri={@address}
      active_section={@section}
      user_tenants={@user_tenants}
      default_tenant_id={assigns[:default_tenant_id]}
      alerts_count={assigns[:alerts_count]}
      static_changed?={assigns[:static_changed?] || false}
    >
      <:heading><.page_heading title={@name} /></:heading>
      <.offline_card />
    </Layouts.app>
    """
  end

  defp notice(assigns) do
    ~H"""
    <main class="min-h-screen">
      <DatabaseBanner.banner current_user={assigns[:current_user]} link={false} />
      <div class="max-w-xl mx-auto px-4 pt-16"><.offline_card /></div>
    </main>
    """
  end

  @doc "The notice, in the place of what a page or one of its sections shows."
  def offline_card(assigns) do
    ~H"""
    <div id="offline-notice" class="alternera-card text-center py-12 px-4">
      <.icon name="hero-circle-stack" class="mx-auto h-12 w-12 text-gray-400" />
      <h3 class="mt-2 text-sm font-semibold text-gray-900 dark:text-white">
        The database is offline. No data could be read.
      </h3>
      <p class="mt-1 text-sm text-gray-500 dark:text-gray-300">
        This page opens by itself when the database is back.
      </p>
    </div>
    """
  end

  defp part(assigns) do
    ~H"""
    <div data-offline-part class="p-4 text-sm text-gray-500 dark:text-gray-300">
      The database is offline. This opens by itself when it is back.
    </div>
    """
  end

  @doc "The name and the section of the page at `address`."
  @spec named(String.t()) :: {String.t(), atom()}
  def named(address) do
    path = URI.parse(address).path || "/"

    Enum.find_value(@pages, {"Alternera", nil}, fn {start, name, section} ->
      if path == start or String.starts_with?(path, start <> "/"), do: {name, section}
    end)
  end
end
