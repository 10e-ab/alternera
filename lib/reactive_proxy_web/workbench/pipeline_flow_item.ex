defmodule ReactiveProxyWeb.Workbench.PipelineFlowItem do
  @moduledoc """
  A pipeline's flow as a Workbench item (`ReactiveProxyWeb.Workbench.Item`),
  keyed `"pipeline-flow:<pipeline id>"`: the read-only diagram of the flow
  page (`PipelinesLive.Flow`), in a tab. Every Flow link of the app opens
  it (`data-workbench-open`, `PipelinesLive.FlowComponents.workbench_key/1`):
  the pipelines list's rows, the editor's heading, the Pipeline Executions'
  cards and a Call step's callee, and inside a flow a wrapper's name and a
  Call step's details.

  The state is a `PipelinesLive.FlowState`, read when the tab opens as the
  user in the tab's tenant; the tab does not follow later saves (the page
  does). Picking a step, closing its details and drawing the wrappers
  change the state here and send it to the Workbench, so switching away and
  back keeps them; the pan, zoom and orientation are the browser's
  (`FlowCanvas`).

  The footer: Edit (or Open in editor) opens the pipeline's editor as a tab
  after this one, and Open as page moves the page behind to the flow page
  and minimises the Workbench.
  """

  use ReactiveProxyWeb, :live_component

  @behaviour ReactiveProxyWeb.Workbench.Item

  require Logger

  import ReactiveProxyWeb.PipelinesLive.FlowComponents, only: [flow_view: 1, edit_link: 1]

  alias ReactiveProxyWeb.PipelinesLive.FlowComponents
  alias ReactiveProxyWeb.PipelinesLive.FlowState
  alias ReactiveProxyWeb.Workbench

  @log "Workbench.PipelineFlowItem"

  # ---- Item ----------------------------------------------------------------

  @impl ReactiveProxyWeb.Workbench.Item
  def type, do: "pipeline-flow"

  @impl ReactiveProxyWeb.Workbench.Item
  def valid_id?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl ReactiveProxyWeb.Workbench.Item
  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    case FlowState.read(id, user, tenant_id) do
      {:ok, state} -> {:ok, state}
      {:error, :not_found} -> {:error, "not readable in tenant #{tenant_id}"}
      {:error, error} -> {:error, error}
    end
  end

  @impl ReactiveProxyWeb.Workbench.Item
  def title(%{pipeline: pipeline}), do: "Flow · " <> pipeline.name

  attr :state, :map, required: true
  attr :target, :string, required: true

  @impl ReactiveProxyWeb.Workbench.Item
  # Called by the Workbench with a plain map, not through HEEx, so it
  # cannot `assign/3`.
  def actions(assigns) do
    ~H"""
    <.edit_link
      id="workbench-pipeline-flow-edit"
      pipeline_id={@state.pipeline.id}
      can_write?={@state.can_write?}
      class="rp-btn rp-btn-primary w-full sm:w-auto"
    />
    <button
      type="button"
      id="workbench-pipeline-flow-page"
      phx-click="open_page"
      phx-target={@target}
      class="rp-btn rp-btn-secondary w-full sm:w-auto"
    >
      <.icon name="hero-arrow-top-right-on-square" class="w-4 h-4 mr-1.5" /> Open as page
    </button>
    """
  end

  # ---- Component -----------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab} = assigns

    {:ok,
     socket
     |> assign(:key, tab.key)
     |> assign(:state, tab.state)}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={Workbench.item_dom_id(@key)} data-workbench-item={@key} class="space-y-3">
      <.callout :if={not @state.pipeline.enabled} kind={:info} size={:sm}>
        This pipeline is disabled: no request runs it.
      </.callout>
      <.flow_view id={Workbench.item_dom_id(@key) <> "-flow"} state={@state} target={@myself} />
    </div>
    """
  end

  @impl Phoenix.LiveComponent
  def handle_event("select_node", %{"path" => path}, socket) do
    {:noreply, put_state(socket, FlowState.select(socket.assigns.state, path))}
  end

  def handle_event("close_node", _params, socket) do
    {:noreply,
     socket
     |> put_state(FlowState.deselect(socket.assigns.state))
     |> push_event("flow-deselect", %{})}
  end

  def handle_event("toggle_wrappers", _params, socket) do
    {:noreply,
     socket
     |> put_state(FlowState.toggle_wrappers(socket.assigns.state))
     |> push_event("flow-refit", %{})}
  end

  def handle_event("open_page", _params, socket) do
    {:noreply,
     Workbench.navigate(socket, FlowComponents.path(socket.assigns.state.pipeline.id), true)}
  end

  def handle_event(event, params, socket) do
    Logger.warning(
      "[#{@log}] Ignoring #{inspect(event)} (#{inspect(params)}): the Workbench's flow " <>
        "does not offer it"
    )

    {:noreply, socket}
  end

  # The component's state is the tab's: the Workbench keeps it, so a tab
  # switched away and back shows what was picked.
  defp put_state(socket, state) do
    send(self(), {:workbench_item_state, socket.assigns.key, state})
    assign(socket, :state, state)
  end
end
