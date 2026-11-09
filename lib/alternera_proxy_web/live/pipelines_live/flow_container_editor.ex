defmodule AlterneraProxyWeb.PipelinesLive.FlowContainerEditor do
  @moduledoc """
  Holds what the flow's container panel (`FlowContainerPanel`) suggests
  that is read from the database: the tenant's store names
  (`StoreRefs.tenant_names/1`, a cache's Store) and the names the other
  pipelines share state under (`FlowEditing.other_shared_names/3`, a
  Throttle's or Circuit breaker's Name). Each is read once, the first time
  a container that suggests it is shown, as `FlowStepEditor` reads them
  for a step, and kept while the component lives.

  The panel's events still go to `target`, the flow's own component: this
  one only renders it.
  """
  use AlterneraProxyWeb, :live_component

  alias AlterneraProxy.Pipelines.StoreRefs
  alias AlterneraProxyWeb.PipelinesLive.FlowContainerPanel
  alias AlterneraProxyWeb.PipelinesLive.FlowEditing

  @impl true
  def mount(socket), do: {:ok, assign(socket, store_names: nil, shared_names: nil)}

  @impl true
  def update(assigns, socket) do
    {:ok, socket |> assign(assigns) |> load_names()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={"#{@flow_id}-container-editor"}>
      <FlowContainerPanel.panel
        id={@flow_id}
        node={@node}
        flow={@flow}
        target={@target}
        current_user={@current_user}
        store_names={@store_names || []}
        shared_names={@shared_names || %{}}
      />
    </div>
    """
  end

  defp load_names(%{assigns: %{node: node, flow: flow}} = socket) do
    case node.kind do
      :cache when is_nil(socket.assigns.store_names) ->
        assign(socket, :store_names, StoreRefs.tenant_names(flow.tenant_id))

      kind when kind in [:throttle, :circuit_breaker] and is_nil(socket.assigns.shared_names) ->
        assign(
          socket,
          :shared_names,
          FlowEditing.other_shared_names(
            flow.tenant_id,
            socket.assigns.current_user,
            Map.get(flow.pipeline, :id) && to_string(flow.pipeline.id)
          )
        )

      _other ->
        socket
    end
  end
end
