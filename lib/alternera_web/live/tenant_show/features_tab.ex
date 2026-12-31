defmodule AlterneraWeb.TenantShow.FeaturesTab do
  @moduledoc """
  LiveComponent for the tenant's Features page: every feature
  (`Alternera.TenantFeatures.all/0`) with a switch, or, for one the
  installation does not have, the reason.

  Turning one on is immediate. Turning one off is too while nothing of it is
  active (`AlterneraWeb.FeatureUse`); else a dialog says what stops and asks,
  and for Pipelines and Tests, which change what happens to traffic, it asks
  for the tenant's name as well. The server checks the name again. Releases
  in use cannot be turned off: the dialog says what to do first.

  The assistant's switch is the one of the Assistant settings page
  (`Assistant.TenantConfig`), which takes effect only with `:multi_user`;
  without it the installation's is the only one and the row has none.

  Only a tenant admin or a super admin opens the tenant page, and the
  resources' policies check it again on each switch.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.Components.SettingRow, only: [applies_at_once: 1]

  import AlterneraWeb.Components.EnabledSwitch, only: [switch_button: 1]

  alias Alternera.Assistant.TenantConfig
  alias Alternera.ErrorMessage
  alias Alternera.Licensing
  alias Alternera.SystemSettings
  alias Alternera.TenantFeatures
  alias AlterneraWeb.FeatureUse

  @type_name [:pipelines, :tests]

  @impl true
  def mount(socket), do: {:ok, close(socket)}

  @impl true
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(:tenant, assigns.tenant)
     |> assign(:current_user, assigns.current_user)
     |> assign(:tenant_query, assigns[:tenant_query] || "")
     |> load()}
  end

  @impl true
  def handle_event("toggle", %{"feature" => id}, socket) do
    case find(socket, id) do
      %{state: :on, id: id} -> ask(socket, id)
      %{state: :off, id: id} -> {:noreply, switch(socket, id, true)}
      _no_switch -> {:noreply, socket}
    end
  end

  def handle_event("typed", %{"name" => name}, socket),
    do: {:noreply, assign(socket, :typed, name)}

  def handle_event("cancel", _params, socket), do: {:noreply, close(socket)}

  def handle_event("confirm", _params, %{assigns: %{asking: %{} = asking}} = socket) do
    if not asking.active.blocked? and
         confirmed?(asking, socket.assigns.typed, socket.assigns.tenant),
       do: {:noreply, socket |> switch(asking.feature.id, false) |> close()},
       else: {:noreply, socket}
  end

  def handle_event("confirm", _params, socket), do: {:noreply, socket}

  defp ask(socket, id) do
    case FeatureUse.read(socket.assigns.tenant.id, id) do
      {:ok, nil} ->
        {:noreply, switch(socket, id, false)}

      {:ok, active} ->
        {:noreply,
         socket
         |> assign(:typed, "")
         |> assign(:asking, %{
           feature: TenantFeatures.get(id),
           active: active,
           type_name?: id in @type_name
         })}

      # Logged by the read. Not turned off: what would stop is unknown.
      {:error, _error} ->
        notify({:error, "What is active could not be read. Nothing was turned off."})
        {:noreply, socket}
    end
  end

  defp switch(socket, :assistant, on?) do
    %{tenant: tenant, current_user: user} = socket.assigns

    case TenantConfig.put(tenant.id, %{enabled: on?}, user) do
      {:ok, _settings} ->
        notify({:success, said(:assistant, on?)})

      # `TenantConfig.put/3` logged it.
      {:error, error} ->
        notify({:error, "The assistant could not be switched: #{ErrorMessage.human(error)}"})
    end

    load(socket)
  end

  defp switch(socket, id, on?) do
    %{tenant: tenant, current_user: user} = socket.assigns

    case TenantFeatures.put(tenant, id, on?, user) do
      {:ok, updated} ->
        # The page's copy of the tenant keeps what it loaded beside the row.
        tenant = %{tenant | features_off: updated.features_off}
        notify({:tenant_updated, tenant})
        notify({:success, said(id, on?)})
        socket |> assign(:tenant, tenant) |> load()

      # Put to use since the dialog looked.
      {:error, :releases_in_use} ->
        notify({:error, "Releases is in use, so it was not turned off."})
        socket

      # `TenantFeatures.put/4` logged it.
      {:error, error} ->
        notify(
          {:error,
           "#{TenantFeatures.get(id).name} could not be switched: #{ErrorMessage.human(error)}"}
        )

        socket
    end
  end

  defp said(id, true), do: "#{TenantFeatures.get(id).name} is on"
  defp said(id, false), do: "#{TenantFeatures.get(id).name} is off. Nothing was deleted."

  defp notify(msg), do: send(self(), {:features_tab_notify, msg})

  defp load(socket) do
    tenant = socket.assigns.tenant

    groups =
      TenantFeatures.all()
      |> Enum.map(&Map.put(&1, :state, state(&1.id, tenant)))
      |> Enum.chunk_by(& &1.group)
      |> Enum.map(fn [%{group: group} | _] = features -> {group, features} end)

    assign(socket, :groups, groups)
  end

  # `:on`, `:off`, or why there is no switch.
  defp state(:assistant, tenant) do
    cond do
      reason = TenantFeatures.unavailable(:assistant) -> reason
      not SystemSettings.assistant_enabled?() -> :installation
      not Licensing.feature_enabled?(:multi_user) -> :installation_wide
      TenantConfig.get(tenant.id).enabled -> :on
      true -> :off
    end
  end

  defp state(id, tenant) do
    cond do
      reason = TenantFeatures.unavailable(id) -> reason
      Atom.to_string(id) in tenant.features_off -> :off
      true -> :on
    end
  end

  defp find(socket, id) do
    socket.assigns.groups
    |> Enum.flat_map(&elem(&1, 1))
    |> Enum.find(&(Atom.to_string(&1.id) == id))
  end

  defp close(socket), do: socket |> assign(:asking, nil) |> assign(:typed, "")

  defp dialog_title(%{active: %{blocked?: true}, feature: feature}),
    do: "#{feature.name} cannot be turned off yet"

  defp dialog_title(%{feature: feature}), do: "Turn off #{feature.name}?"

  @doc false
  def confirmed?(%{type_name?: false}, _typed, _tenant), do: true
  def confirmed?(_asking, typed, tenant), do: String.trim(typed) == String.trim(tenant.name)

  defp reason(:unlicensed), do: "Not licensed"
  defp reason(:installation), do: "Off for this installation"
  defp reason(:restart_needed), do: "Needs a restart"
  defp reason(:installation_wide), do: "Set for the installation"
end
