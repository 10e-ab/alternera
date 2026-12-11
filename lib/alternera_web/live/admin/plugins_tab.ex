defmodule AlterneraWeb.Admin.PluginsTab do
  @moduledoc """
  The **Plugins** page, at two scopes: the Admin page's (the installation:
  a super admin turns a plugin off for every tenant, and reads the
  installation settings) and the tenant page's (a tenant admin turns a
  plugin off for their tenant).

  Each built-in plugin is a row with its package, the pipelines that use
  it (every tenant's at the installation, the tenant's own on the tenant
  page) and a switch (`Pipelines.PluginSwitches`). A tenant's switch
  cannot turn on what the installation turned off: the row says so and
  its switch is disabled. A plugin the installation settings file pins
  (`enabled:`) shows "set by configuration" with its switch disabled, at
  both scopes. Turning off a plugin that pipelines use asks first, listing
  them; their steps stay as stored and run again once it is back on.

  At the installation the page also shows the installation settings
  (`Plugins.InstallationSettings`) read-only: each package's values, where
  each came from (the file or an environment variable), secrets masked, and
  a "Needs setup" callout for required settings that are missing.

  The writes check the role again: a super admin at the installation, the
  page's `can_manage` at a tenant.
  """

  use AlterneraWeb, :live_component

  require Logger

  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.PluginSwitches
  alias Alternera.Pipelines.PluginUsage
  alias Alternera.Plugins.InstallationSettings

  import AlterneraWeb.Components.EnabledSwitch, only: [switch_button: 1]

  @impl true
  def mount(socket) do
    {:ok, assign(socket, confirming: nil, result: nil, usage_error?: false)}
  end

  @impl true
  def update(assigns, socket) do
    tenant = Map.get(assigns, :tenant)
    # Which pipelines use each plugin is read on mount and when the scope
    # changes, not on every parent render or switch: it reads every pipeline.
    scope_changed? = not Map.has_key?(socket.assigns, :usage) or socket.assigns.tenant != tenant

    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:current_user, assigns.current_user)
      |> assign(:tenant, tenant)
      |> assign(:can_manage, Map.get(assigns, :can_manage, false))

    {:ok, socket |> then(&if(scope_changed?, do: load_usage(&1), else: &1)) |> load()}
  end

  defp tenant_id(%{assigns: %{tenant: nil}}), do: nil
  defp tenant_id(%{assigns: %{tenant: tenant}}), do: tenant.id

  defp load_usage(socket) do
    tenant_id = tenant_id(socket)
    ids = Enum.map(PluginRegistry.all(), & &1.__plugin__().id)

    {usage, usage_error?} =
      case PluginUsage.pipelines_using(ids, if(tenant_id, do: [tenant_id: tenant_id], else: [])) do
        {:ok, usage} -> {usage, false}
        {:error, _logged} -> {%{}, true}
      end

    assign(socket, usage: usage, usage_error?: usage_error?)
  end

  # The switches' state, read afresh; the usage as `load_usage/1` last read it.
  defp load(socket) do
    tenant_id = tenant_id(socket)

    rows =
      PluginRegistry.all()
      |> Enum.map(&row(&1, tenant_id, socket.assigns.usage))
      |> Enum.sort_by(&String.downcase(&1.name))

    socket
    |> assign(:rows, rows)
    |> assign(:settings, if(tenant_id, do: nil, else: InstallationSettings.report()))
  end

  defp row(plugin, tenant_id, usage) do
    meta = plugin.__plugin__()
    app = package(plugin)

    %{
      id: meta.id,
      name: meta.name,
      package: app,
      version: app && Application.spec(app, :vsn) |> then(&(&1 && to_string(&1))),
      pin: PluginSwitches.pin(meta.id),
      installation: PluginSwitches.off_reason(meta.id, nil),
      here: PluginSwitches.off_reason(meta.id, tenant_id),
      pipelines: Map.get(usage, meta.id, [])
    }
  end

  defp package(plugin) do
    # `get_application/1` answers `:undefined` for a module not loaded yet.
    Code.ensure_loaded(plugin)

    case :application.get_application(plugin) do
      {:ok, :alternera} -> nil
      {:ok, app} -> app
      :undefined -> nil
    end
  end

  @impl true
  def handle_event("toggle_plugin", %{"plugin" => id}, socket) do
    # Read afresh: the page may be stale, and the switch is only disabled in
    # the browser.
    socket = load(socket)
    row = Enum.find(socket.assigns.rows, &(&1.id == id))

    cond do
      row == nil or not allowed?(socket) or held?(socket, row) ->
        Logger.warning(
          "Plugins page: switch of #{inspect(id)} refused for #{socket.assigns.current_user.email}"
        )

        {:noreply, assign(socket, :result, {:error, "You may not change this plugin here."})}

      row.here == nil and row.pipelines != [] ->
        {:noreply, assign(socket, confirming: row, result: nil)}

      row.here == nil ->
        turn_off(socket, row)

      true ->
        turn_on(socket, row)
    end
  end

  def handle_event("confirm_off", _params, socket) do
    case socket.assigns.confirming do
      nil -> {:noreply, socket}
      row -> socket |> assign(:confirming, nil) |> turn_off(row)
    end
  end

  def handle_event("cancel_off", _params, socket),
    do: {:noreply, assign(socket, :confirming, nil)}

  # A pin holds a plugin at both scopes; the installation's switch holds it
  # on a tenant's page.
  defp held?(_socket, %{pin: pin}) when pin != nil, do: true
  defp held?(socket, %{installation: :installation}), do: socket.assigns.tenant != nil
  defp held?(_socket, _row), do: false

  defp allowed?(socket) do
    if socket.assigns.tenant,
      do: socket.assigns.can_manage == true,
      else: socket.assigns.current_user.is_super_admin == true
  end

  defp turn_off(socket, row) do
    case PluginSwitches.turn_off(
           row.id,
           tenant_id(socket),
           socket.assigns.current_user.email |> to_string()
         ) do
      :ok ->
        {:noreply,
         socket
         |> assign(:result, {:success, "#{row.name} is off#{scope_text(socket)}."})
         |> load()}

      {:error, reason} ->
        Logger.error("Plugins page: #{row.id} could not be turned off: #{inspect(reason)}")
        {:noreply, assign(socket, :result, {:error, refusal(reason, row)})}
    end
  end

  defp turn_on(socket, row) do
    case PluginSwitches.turn_on(row.id, tenant_id(socket)) do
      :ok ->
        {:noreply,
         socket
         |> assign(:result, {:success, "#{row.name} is on#{scope_text(socket)}."})
         |> load()}

      {:error, reason} ->
        Logger.error("Plugins page: #{row.id} could not be turned on: #{inspect(reason)}")
        {:noreply, assign(socket, :result, {:error, refusal(reason, row)})}
    end
  end

  defp scope_text(socket),
    do: if(socket.assigns.tenant, do: " for this tenant", else: " for every tenant")

  defp refusal(:pinned, row), do: "#{row.name} is set by the installation's configuration."
  defp refusal(:unknown_plugin, row), do: "#{row.name} is not a plugin of this build."
  defp refusal(_reason, row), do: "#{row.name} could not be changed; see the error log."

  # What the row's state column says.
  defp state_text(%{pin: pin}) when pin != nil, do: "Set by configuration"
  defp state_text(%{here: nil}), do: "On"
  defp state_text(%{here: :installation}), do: "Off for every tenant"
  defp state_text(%{here: :tenant}), do: "Off for this tenant"
  defp state_text(%{here: :configuration}), do: "Off"

  # A switch is disabled while the configuration pins the plugin, and on a
  # tenant page while the installation has it off.
  defp switch_disabled?(row, tenant, can_manage) do
    row.pin != nil or (tenant != nil and row.installation != nil) or
      (tenant != nil and not can_manage)
  end

  defp source_text({:env, variable}), do: variable
  defp source_text(:file), do: "file"
  defp source_text(_other), do: "default"

  defp value_text(value) when is_binary(value), do: value
  defp value_text(value), do: inspect(value, pretty: false, limit: 20, printable_limit: 200)

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="space-y-6">
      <.alternera_section
        title="Plugins"
        description={
          if @tenant,
            do:
              "The plugins this tenant's pipelines may use. One turned off is left out of the step picker and the assistant, a new step of it is refused, and the steps that pipelines hold stay as they are but do not run until it is back on.",
            else:
              "The plugins built into this installation. One turned off here is off for every tenant: left out of the step picker and the assistant, a new step of it refused, and the steps that pipelines hold kept but not run until it is back on."
        }
      >
        <:action>
          <.help_link :if={@tenant} topic={:tenant_plugins} />
          <.help_link :if={!@tenant} topic={:admin_plugins} />
        </:action>

        <.callout :if={@result} id="plugins-result" kind={elem(@result, 0)} class="mb-4">
          {elem(@result, 1)}
        </.callout>

        <.callout :if={@usage_error?} id="plugins-usage-error" kind={:error} class="mb-4">
          The pipelines that use each plugin could not be counted.
        </.callout>

        <div class="overflow-x-auto">
          <table id="plugins" class="alternera-table text-sm">
            <thead>
              <tr>
                <th>Plugin</th>
                <th>Package</th>
                <th class="text-right">Pipelines</th>
                <th>State</th>
                <th class="text-right"><span class="sr-only">On or off</span></th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @rows} id={"plugin-#{row.id}"}>
                <td>
                  <div class="font-medium">{row.name}</div>
                  <div class="font-mono text-xs text-gray-500 dark:text-gray-300">{row.id}</div>
                </td>
                <td class="text-xs">
                  <%= if row.package do %>
                    <%!-- A line may break after an underscore, never inside a word. --%>
                    <div class="font-mono" phx-no-format><%= for {part, index} <- Enum.with_index(String.split(to_string(row.package), "_")) do %><%= if index > 0 do %>_<wbr /><% end %>{part}<% end %></div>
                    <div class="text-gray-500 dark:text-gray-300">{row.version}</div>
                  <% else %>
                    <span class="text-gray-500 dark:text-gray-300">Core</span>
                  <% end %>
                </td>
                <td class="text-right tabular-nums" id={"plugin-#{row.id}-pipelines"}>
                  {length(row.pipelines)}
                </td>
                <td id={"plugin-#{row.id}-state"}>
                  <.alternera_badge color={if row.here == nil, do: "sky", else: "gray"}>
                    {state_text(row)}
                  </.alternera_badge>
                </td>
                <td class="text-right">
                  <.switch_button
                    id={"plugin-#{row.id}-switch"}
                    checked={row.here == nil}
                    aria-label={"#{row.name} on"}
                    phx-click="toggle_plugin"
                    phx-value-plugin={row.id}
                    phx-target={@myself}
                    disabled={switch_disabled?(row, @tenant, @can_manage)}
                    title={
                      cond do
                        row.pin != nil -> "Set by the installation's configuration"
                        @tenant && row.installation -> "Turned off by the installation"
                        true -> nil
                      end
                    }
                  />
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.alternera_section>

      <.alternera_section
        :if={@settings}
        title="Installation settings"
        description="What the installation settings file and the environment variables over it set for each package, read when the node started. Edit the file and restart to change them."
      >
        <p class="text-sm text-gray-600 dark:text-gray-300 mb-4" id="installation-settings">
          <%= if @settings.path do %>
            Read from <code class="font-mono">{@settings.path}</code>.
          <% else %>
            No settings file: set <code class="font-mono">ALTERNERA_PLUGINS_CONFIG</code>
            to one to configure the packages below.
          <% end %>
        </p>

        <div class="space-y-4">
          <div
            :for={package <- @settings.packages}
            id={"installation-settings-#{package.app}"}
            class="border-t border-gray-200 dark:border-gray-700 pt-4 first:border-t-0 first:pt-0"
          >
            <h3 class="font-mono text-sm font-medium">{package.app}</h3>
            <p :if={package.plugins != []} class="text-xs text-gray-500 dark:text-gray-300 mb-2">
              Plugins: {Enum.join(package.plugins, ", ")}
            </p>

            <.callout
              :if={package.missing != []}
              id={"installation-settings-#{package.app}-missing"}
              kind={:warning}
              class="my-2"
            >
              <:title>Needs setup</:title>
              Required and not set: {Enum.join(package.missing, ", ")}. Its steps fail with that
              message until the settings file sets them.
            </.callout>

            <%= if package.values == [] do %>
              <p class="text-sm text-gray-500 dark:text-gray-300">
                Nothing set: every key at its default.
              </p>
            <% else %>
              <.alternera_detail_list layout="rows" size="xs">
                <:item :for={{key, value} <- package.values} label={to_string(key)}>
                  <span class="font-mono break-all">{value_text(value)}</span>
                  <span class="ml-2 text-gray-500 dark:text-gray-300">
                    ({source_text(Map.get(package.sources, to_string(key)))})
                  </span>
                </:item>
              </.alternera_detail_list>
            <% end %>
          </div>
        </div>
      </.alternera_section>

      <.alternera_modal
        :if={@confirming}
        id="plugin-off-modal"
        title={"Turn off #{@confirming.name}"}
        on_cancel="cancel_off"
        on_cancel_target={@myself}
        size="md"
      >
        <:body>
          <p class="text-sm text-gray-700 dark:text-gray-200 mb-3">
            {length(@confirming.pipelines)} {if length(@confirming.pipelines) == 1,
              do: "pipeline uses",
              else: "pipelines use"} it. Their steps stay as they are and do not run while it is off;
            turning it back on restores them with no edit.
          </p>
          <ul id="plugin-off-pipelines" class="text-sm space-y-1 max-h-64 overflow-y-auto">
            <li :for={pipeline <- @confirming.pipelines} id={"plugin-off-pipeline-#{pipeline.id}"}>
              <%= if @tenant do %>
                <.link
                  navigate={~p"/pipelines/#{pipeline.id}/flow"}
                  class="text-blue-600 dark:text-blue-400 hover:underline"
                >
                  {pipeline.name}
                </.link>
              <% else %>
                {pipeline.name}
                <span class="text-gray-500 dark:text-gray-300">({pipeline.tenant_name})</span>
              <% end %>
            </li>
          </ul>
        </:body>
        <:actions>
          <.alternera_button variant="secondary" phx-click="cancel_off" phx-target={@myself}>
            Cancel
          </.alternera_button>
          <.alternera_button
            id="plugin-off-confirm"
            variant="danger"
            phx-click="confirm_off"
            phx-target={@myself}
          >
            Turn off
          </.alternera_button>
        </:actions>
      </.alternera_modal>
    </div>
    """
  end
end
