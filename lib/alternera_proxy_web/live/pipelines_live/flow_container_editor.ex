defmodule AlterneraProxyWeb.PipelinesLive.FlowContainerEditor do
  @moduledoc """
  Holds what the flow's container panel (`FlowContainerPanel`) suggests
  that is read from the database: the tenant's store names
  (`StoreRefs.tenant_names/1`, a cache's Store) and the names the other
  pipelines share state under (`FlowEditing.other_shared_names/3`, a
  Throttle's or Circuit breaker's Name). Each is read the first time a
  container that suggests it is shown, as `FlowStepEditor` reads them for
  a step, and kept while the component lives; the shared names are read
  again when another pipeline of the tenant is saved or deleted
  (`OtherPipelines`). A cache's Key also suggests the fields the
  pipeline's json parameters' schemas declare (`Editor.input_fields/2`),
  read again only when the drawn pipeline's parameters change.

  The panel's events still go to `target`, the flow's own component: this
  one only renders it.
  """
  use AlterneraProxyWeb, :live_component

  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxy.Pipelines.StoreRefs
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.FlowContainerPanel
  alias AlterneraProxyWeb.PipelinesLive.FlowEditing
  alias AlterneraProxyWeb.PipelinesLive.OtherPipelines

  @impl true
  def mount(socket),
    do: {:ok, assign(socket, store_names: nil, shared_names: nil, input_fields_of: nil)}

  @impl true
  def update(%{other_pipelines_changed: ids}, socket),
    do: {:ok, OtherPipelines.note(socket, ids, own_id(socket.assigns.flow))}

  def update(%{refresh_other_pipelines: true}, socket) do
    {:ok, socket |> OtherPipelines.refreshed() |> assign(:shared_names, nil) |> load_names()}
  end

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
        input_fields={input_fields(@input_fields_of)}
      />
    </div>
    """
  end

  defp load_names(%{assigns: %{node: node, flow: flow}} = socket) do
    case node.kind do
      :cache ->
        socket
        |> then(fn socket ->
          if is_nil(socket.assigns.store_names),
            do: assign(socket, :store_names, StoreRefs.tenant_names(flow.tenant_id)),
            else: socket
        end)
        |> load_input_fields(flow)

      kind when kind in [:throttle, :circuit_breaker] and is_nil(socket.assigns.shared_names) ->
        assign(
          socket,
          :shared_names,
          FlowEditing.other_shared_names(
            flow.tenant_id,
            socket.assigns.current_user,
            own_id(flow)
          )
        )

      _other ->
        socket
    end
  end

  # Keyed by the drawn pipeline's parameters, so an edit to them reads the
  # schemas again and any other edit does not.
  defp load_input_fields(socket, flow) do
    pipeline = FlowContainerPanel.drawn(flow)
    parameters = Map.get(pipeline, :parameters)

    case socket.assigns.input_fields_of do
      {^parameters, _fields} ->
        socket

      _stale ->
        fields = Editor.input_fields(pipeline, SchemaRegistry.lookup(flow.tenant_id, :newest))
        assign(socket, :input_fields_of, {parameters, fields})
    end
  end

  defp input_fields({_parameters, fields}), do: fields
  defp input_fields(nil), do: []

  defp own_id(flow), do: Map.get(flow.pipeline, :id) && to_string(flow.pipeline.id)
end
