defmodule Alternera.Landscape.ChangedNotifier do
  @moduledoc """
  Says on PubSub (`topic/0`, every node) that a tenant's systems or
  endpoints changed, after the change is committed, so that what is built
  from them (the live call counts' host index, `Alerts.Live`) is rebuilt
  at once rather than on a timer.
  """

  use Ash.Notifier

  @topic "landscape:changed"

  @doc "The topic: messages are `{:landscape_changed, tenant_id}`."
  def topic, do: @topic

  @doc "Says the tenant's systems changed."
  def broadcast(tenant_id) when is_binary(tenant_id),
    do: Phoenix.PubSub.broadcast(Alternera.PubSub, @topic, {:landscape_changed, tenant_id})

  def broadcast(_tenant_id), do: :ok

  @impl true
  def notify(%Ash.Notifier.Notification{data: data}) do
    broadcast(Map.get(data, :tenant_id))
    :ok
  end
end
