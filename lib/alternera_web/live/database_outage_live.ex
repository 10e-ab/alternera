defmodule AlterneraWeb.DatabaseOutageLive do
  @moduledoc """
  What works and what waits while the database is away, at `/database-outage`:
  where the banner (`Components.DatabaseBanner`) leads. For every signed-in
  user, and it opens without the database (`AlterneraWeb.OfflineGuard`).

  The persistent stores that stop or can only be read
  (`Components.StoresInOutage`) are those of the user's tenants, and of every
  tenant for a super admin.

  A super admin also sees each node's state and the certificates that end soon,
  which cannot be renewed meanwhile, and can take access away from a
  user, an API key, a client or a client's key
  (`Alternera.Proxy.SignInCopy.take_access/3`), for the time the ordinary
  pages cannot: also while it answers and cannot save. Who does that is looked
  up again for each click (`AlterneraWeb.SuperAdminNow`). With the database
  there the page says so and offers none of it.
  """
  use AlterneraWeb, :live_view

  import AlterneraWeb.NotificationHelpers
  import AlterneraWeb.Components.SettingRow, only: [settings_section: 1]

  require Logger

  alias Alternera.Pipelines.Store.Outage
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.DatabaseHealth.Nodes
  alias Alternera.Proxy.NodeSnapshot.Expiring
  alias Alternera.Proxy.SignInCopy
  alias AlterneraWeb.Admin.OfflineModePage
  alias AlterneraWeb.Components.DatabaseBanner
  alias AlterneraWeb.Components.StoresInOutage
  alias AlterneraWeb.Components.TrustedRoots
  alias AlterneraWeb.Settings.Shared.TimezoneHelpers
  alias AlterneraWeb.SuperAdminNow

  @works_offline true

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}

  @refresh_ms 3_000
  @found 50
  @kinds %{
    "user" => :user,
    "api_key" => :api_key,
    "client" => :client,
    "client_key" => :client_key
  }

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    admin? = SuperAdminNow.shown?(user)

    {:ok,
     socket
     |> assign(:page_title, "Database outage")
     |> assign(:current_scope, user)
     |> assign(:current_uri, "/database-outage")
     |> assign(:timezone, TimezoneHelpers.user_timezone(user))
     |> assign(:admin?, admin?)
     |> assign(:nodes, if(admin?, do: [Nodes.local()], else: []))
     |> assign(:text, "")
     |> assign(:found, [])
     |> assign_state()
     |> assign_stores()
     |> ask_nodes()}
  end

  @impl true
  def handle_params(_params, uri, socket) do
    %URI{path: path, query: query} = URI.parse(uri)
    {:noreply, assign(socket, :current_uri, if(query, do: "#{path}?#{query}", else: path))}
  end

  @impl true
  def handle_event("search", %{"text" => text}, socket) when is_binary(text) do
    {:noreply, socket |> assign(:text, text) |> find()}
  end

  def handle_event("take", %{"kind" => kind, "id" => id}, socket) when is_map_key(@kinds, kind) do
    with {:ok, user} <- SuperAdminNow.fetch(socket.assigns.current_user),
         :ok <- SignInCopy.take_access(@kinds[kind], id, user) do
      {:noreply, socket |> find() |> notify_success("Taken away, on every node")}
    else
      :error ->
        {:noreply, notify_error(socket, "Only an administrator of the installation can do this")}

      {:error, why} ->
        Logger.warning("[DatabaseOutage] access of #{kind} #{id} was not taken: #{why}")
        {:noreply, socket |> assign_state() |> find() |> notify_error(why)}
    end
  end

  @impl true
  def handle_async(:nodes, result, socket) do
    Process.send_after(self(), :ask_nodes, @refresh_ms)

    case result do
      {:ok, nodes} ->
        {:noreply, socket |> assign(:nodes, nodes) |> assign_state()}

      {:exit, reason} ->
        Logger.error("[DatabaseOutage] the nodes' state could not be read: #{inspect(reason)}")
        {:noreply, assign_state(socket)}
    end
  end

  @impl true
  def handle_info(:ask_nodes, socket), do: {:noreply, ask_nodes(socket)}

  def handle_info(message, socket) do
    Logger.debug("[DatabaseOutage] message ignored: #{inspect(message, limit: 5)}")
    {:noreply, socket}
  end

  @doc "Called by `AlterneraWeb.OfflineGuard`."
  def database_health_changed(socket), do: socket |> assign_state() |> assign_stores()

  defp ask_nodes(%{assigns: %{admin?: false}} = socket), do: socket

  defp ask_nodes(socket) do
    if connected?(socket), do: start_async(socket, :nodes, &Nodes.all/0), else: socket
  end

  defp assign_state(socket) do
    socket
    |> assign(:state, state(DatabaseHealth.status()))
    |> assign(:may_take?, socket.assigns.admin? and SignInCopy.keeps_decisions?())
    |> assign_ending()
    |> assign(:kept, if(socket.assigns.admin?, do: Outage.kept(), else: 0))
  end

  # Names of every tenant: for an administrator of the installation. With the
  # database there, notifications tell of them in time to renew them.
  defp assign_ending(%{assigns: %{admin?: true, state: state}} = socket) when state != :online,
    do: assign(socket, :ending, Expiring.soon())

  defp assign_ending(socket), do: assign(socket, :ending, [])

  # Goes through the tenants' pipelines, so not with every round of the nodes:
  # when the page opens, and when the database goes or comes.
  defp assign_stores(%{assigns: %{admin?: true}} = socket),
    do: assign(socket, :stores, StoresInOutage.rows())

  defp assign_stores(socket) do
    ids = for membership <- socket.assigns.user_tenants, do: membership.tenant_id
    assign(socket, :stores, StoresInOutage.rows(ids))
  end

  # From the first check without an answer, which is before it is `:offline`.
  defp state(%{state: :online}),
    do: if(DatabaseHealth.readable?(), do: :online, else: :offline)

  defp state(%{state: state}), do: state

  # Only who may see it is answered, whatever the browser sends.
  defp find(socket) do
    found =
      if SuperAdminNow.shown?(socket.assigns.current_user) and SignInCopy.keeps_decisions?(),
        do: SignInCopy.find_access(socket.assigns.text, @found),
        else: []

    assign(socket, :found, found)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      page={:list}
      flash={@flash}
      current_user={@current_user}
      current_scope={@current_scope}
      current_uri={@current_uri}
      user_tenants={@user_tenants}
      default_tenant_id={@default_tenant_id}
      environment_picker={assigns[:environment_picker]}
      static_changed?={@static_changed?}
      alerts_count={assigns[:alerts_count]}
      persistent_notifications={@persistent_notifications}
    >
      <:heading>
        <.page_heading title="Database outage">
          <.help_link topic={:database_outage} />
        </.page_heading>
      </:heading>
      <div class="space-y-4" id="database-outage" data-state={@state}>
        <.callout :if={@state == :online} id="database-outage-online" kind={:success}>
          <:title>The database is online</:title>
          Nothing waits for it. While it is away, this page says what works and what does not.
        </.callout>
        <.callout :if={@state == :cannot_save} id="database-outage-read-only" kind={:warning}>
          <:title>The database is read-only</:title>
          Everything can be looked at. Changes, schedules and triggers wait until it can save again.
        </.callout>

        <div :if={@state != :cannot_save} class="grid gap-4 lg:grid-cols-2">
          <.settings_section
            id="database-outage-works"
            title={if @state == :online, do: "Works without it", else: "Works now"}
          >
            <.points icon="hero-check" class="text-sky-600 dark:text-sky-400">
              <:item>Traffic through the proxy, with its pipelines and tests</:item>
              <:item>Clients signing in to the proxy</:item>
              <:item>Signing in here, with your usual password</:item>
              <:item>
                <.link navigate="/monitor" class="underline">Live</.link>, with the traffic as it passes
              </:item>
              <:item>Persistent stores, as each is set to work in an outage</:item>
            </.points>
          </.settings_section>
          <.settings_section
            id="database-outage-waits"
            title={if @state == :online, do: "Would wait for it", else: "Waits for the database"}
          >
            <.points icon="hero-pause" class="text-orange-600 dark:text-orange-400">
              <:item>Search, and everything recorded before</:item>
              <:item>Changes to settings, pipelines, tests and users</:item>
              <:item>Schedules, triggers and alerts</:item>
              <:item>
                Persistent stores that are set to refuse, and writes to those that are read only
              </:item>
            </.points>
          </.settings_section>
        </div>

        <.settings_section
          :if={@stores != [] or @kept > 0}
          id="database-outage-stores"
          title="Persistent stores"
        >
          <:description>
            {if @state == :online, do: "These would stop", else: "These stop"} or can only be read until the database is back. The others take reads and writes.
          </:description>
          <p
            :if={@kept > 0}
            id="database-outage-kept"
            class="mb-2 text-sm text-gray-700 dark:text-gray-300"
          >
            Writes this node keeps in memory and stores when the database is back: {@kept}
          </p>
          <StoresInOutage.stores_in_outage
            :if={@stores != []}
            id="database-outage-stores-table"
            stores={@stores}
            timezone={@timezone}
            now?={@state != :online}
          />
        </.settings_section>

        <.settings_section :if={@admin?} id="database-outage-nodes" title="Nodes">
          <OfflineModePage.node_states nodes={@nodes} timezone={@timezone} />
        </.settings_section>

        <.settings_section
          :if={@ending != []}
          id="database-outage-certificates"
          title="Certificates that end soon"
        >
          <:description>
            None can be renewed until the database is back. These end within {Expiring.days()} days,
            or ended in the last {Expiring.ended_days()}.
          </:description>
          <div class="overflow-x-auto">
            <table class="alternera-table alternera-table-compact text-sm">
              <thead>
                <tr>
                  <th>Name</th>
                  <th>What it is</th>
                  <th>Tenant</th>
                  <th>Ends</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={certificate <- @ending}>
                  <td>{certificate.name}</td>
                  <td>{certificate_word(certificate.kind)}</td>
                  <td>{certificate.tenant || "The installation"}</td>
                  <td class="whitespace-nowrap">
                    <span :if={DateTime.before?(certificate.ends_at, DateTime.utc_now())}>
                      Ended
                    </span>
                    {TrustedRoots.format_time(certificate.ends_at, @timezone)}
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </.settings_section>

        <.settings_section :if={@may_take?} id="database-outage-access" title="Take access away">
          <:description>
            For when one user or client is the trouble. It applies at once on every node, and is
            written to the database when that is back. Giving access back waits for the database.
          </:description>
          <form id="database-outage-search" phx-change="search" phx-submit="search">
            <input
              type="search"
              name="text"
              value={@text}
              id="database-outage-text"
              class="alternera-input w-80"
              placeholder="Name or address"
              aria-label="Find a user, an API key or a client by name or address"
              autocomplete="off"
              phx-debounce="200"
            />
          </form>
          <p
            :if={@found == [] and String.trim(@text) != ""}
            id="database-outage-none"
            class="text-sm text-gray-500 dark:text-gray-300"
          >
            Nobody who can sign in has that in their name.
          </p>
          <div :if={@found != []} class="overflow-x-auto">
            <table
              id="database-outage-found"
              class="alternera-table alternera-table-compact text-sm"
            >
              <thead>
                <tr>
                  <th>Name</th>
                  <th>What it is</th>
                  <th>Tenant</th>
                  <th><span class="sr-only">Action</span></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={access <- @found} id={"access-#{access.kind}-#{access.id}"}>
                  <td>{access.name}</td>
                  <td>{what(access)}</td>
                  <td>{Enum.join(access.tenants, ", ")}</td>
                  <td class="text-right">
                    <span
                      :if={access.taken}
                      data-taken
                      class="text-xs text-gray-600 dark:text-gray-300"
                    >
                      {taken_word(access.kind)} by {access.taken.by} at {DatabaseBanner.clock(
                        access.taken.at,
                        @current_user
                      )}
                    </span>
                    <button
                      :if={!access.taken}
                      type="button"
                      phx-click="take"
                      phx-value-kind={access.kind}
                      phx-value-id={access.id}
                      data-confirm={"#{take_word(access.kind)} #{access.name}? It applies at once on every node. Giving access back waits for the database."}
                      class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
                    >
                      {take_word(access.kind)}
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
            <p
              :if={length(@found) == most_found()}
              class="mt-2 text-xs text-gray-600 dark:text-gray-300"
            >
              The first {most_found()}. Type more of the name to find others.
            </p>
          </div>
        </.settings_section>
      </div>
    </Layouts.app>
    """
  end

  attr :icon, :string, required: true
  attr :class, :string, required: true
  slot :item, required: true

  defp points(assigns) do
    ~H"""
    <ul class="space-y-2 text-sm text-gray-700 dark:text-gray-300">
      <li :for={item <- @item} class="flex items-start gap-2">
        <.icon name={@icon} class={["mt-0.5 h-4 w-4 flex-shrink-0", @class]} />
        <span>{render_slot(item)}</span>
      </li>
    </ul>
    """
  end

  defp most_found, do: @found

  defp certificate_word("tenant_cert"), do: "Tenant certificate"
  defp certificate_word("upstream_ca_cert"), do: "Upstream CA certificate"
  defp certificate_word("upstream_client_cert"), do: "Upstream client certificate"
  defp certificate_word("proxy_client_cert"), do: "Access certificate"
  defp certificate_word("server_cert"), do: "Server certificate"
  defp certificate_word("endpoint_cert"), do: "Endpoint certificate"

  defp what(%{kind: :user}), do: "User"
  defp what(%{kind: :client}), do: "Client"
  defp what(%{kind: :api_key, of: nil}), do: "API key"
  defp what(%{kind: :api_key, of: of}), do: "API key of #{of}"
  defp what(%{kind: :client_key, of: nil}), do: "Client's key"
  defp what(%{kind: :client_key, of: of}), do: "Key of #{of}"

  defp take_word(:user), do: "Block"
  defp take_word(:client), do: "Turn off"
  defp take_word(_key), do: "Revoke"

  defp taken_word(:user), do: "Blocked"
  defp taken_word(:client), do: "Turned off"
  defp taken_word(_key), do: "Revoked"
end
