defmodule AlterneraProxyWeb.PipelinesLive.TriggerUpdates do
  @moduledoc """
  Keeps the Pipelines page's Triggers tab (`PipelinesLive.TriggersTab`)
  current: the page subscribes to its tenant's trigger writes
  (`Triggers.tenant_topic/1`, a save in the Workbench, a switch, a delete)
  and state writes (`Triggers.State.topic/1`, a runner's counters, last
  runs and failures), and tells the tab to read them again.

  A state write comes at most every `Triggers.State.flush_every_ms/0` per
  runner, and only when something happened; a tenant with many busy
  triggers still sends several a second. So what the page hears is
  gathered: the first message arms one read `@coalesce_ms` later, and
  those that come before it fires join it. A read for state writes alone
  reads just those triggers' states (`refresh: {:states, ids}`); one
  with a trigger write among them reads everything (`refresh: :all`).
  Nothing is read while another tab is shown; the tab reads everything
  when it is shown again.
  """

  alias AlterneraProxy.Pipelines.Triggers
  alias AlterneraProxy.Pipelines.Triggers.State
  alias AlterneraProxyWeb.PipelinesLive.TriggersTab

  @coalesce_ms 1_000

  @doc "The id the page renders the Triggers tab's component under."
  @spec component_id() :: String.t()
  def component_id, do: "pipelines-triggers-tab-component"

  @doc "How long what the page hears is gathered before the tab reads once."
  @spec coalesce_ms() :: pos_integer()
  def coalesce_ms, do: @coalesce_ms

  @doc "Subscribes the calling page to `tenant_id`'s trigger and state writes."
  @spec subscribe(String.t() | nil) :: :ok
  def subscribe(nil), do: :ok

  def subscribe(tenant_id) do
    :ok = Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, Triggers.tenant_topic(tenant_id))
    :ok = Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, State.topic(tenant_id))
  end

  @doc "Moves the calling page's subscription from tenant `old` to tenant `new`."
  @spec switch(String.t() | nil, String.t() | nil) :: :ok
  def switch(old, new) do
    if old do
      Phoenix.PubSub.unsubscribe(AlterneraProxy.PubSub, Triggers.tenant_topic(old))
      Phoenix.PubSub.unsubscribe(AlterneraProxy.PubSub, State.topic(old))
    end

    subscribe(new)
  end

  @doc """
  What the page does with a message it heard about `tenant_id`'s triggers:
  `what` is the trigger whose state was written, or `:all` for a trigger
  write. When the Triggers tab is shown for that tenant, it joins the
  armed read, arming one when there is none. A message about another
  tenant (sent before a switch) is dropped.
  """
  @spec heard(Phoenix.LiveView.Socket.t(), String.t() | nil, String.t() | :all) ::
          Phoenix.LiveView.Socket.t()
  def heard(socket, tenant_id, what) do
    %{assigns: assigns} = socket

    if tenant_id == assigns[:tenant_id] and assigns[:active_tab] == "triggers" do
      armed = Map.get(assigns, :trigger_updates_armed)
      if is_nil(armed), do: Process.send_after(self(), :trigger_updates_due, @coalesce_ms)
      Phoenix.Component.assign(socket, :trigger_updates_armed, join(armed, what))
    else
      socket
    end
  end

  defp join(:all, _what), do: :all
  defp join(_armed, :all), do: :all
  defp join(nil, id), do: MapSet.new([id])
  defp join(ids, id), do: MapSet.put(ids, id)

  @doc "The armed read is due: the tab reads again, if it is still shown."
  @spec due(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def due(socket) do
    armed = Map.get(socket.assigns, :trigger_updates_armed)

    if socket.assigns[:active_tab] == "triggers" and armed != nil do
      refresh = if armed == :all, do: :all, else: {:states, MapSet.to_list(armed)}
      Phoenix.LiveView.send_update(TriggersTab, id: component_id(), refresh: refresh)
    end

    Phoenix.Component.assign(socket, :trigger_updates_armed, nil)
  end
end
