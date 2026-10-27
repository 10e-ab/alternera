defmodule ReactiveProxyWeb.Workbench.PipelineExecutionsItem do
  @moduledoc """
  An exchange's pipeline executions as a Workbench item
  (`ReactiveProxyWeb.Workbench.Item`), keyed
  `"pipeline-executions:<exchange id>"`: what the Pipeline Executions modal
  (`ReactiveProxyWeb.Components.PipelineExecutionsModal`) shows, in a tab.

  The tab's state is the modal's map (`PipelineExecutionsModal.view/3`),
  read once when the tab opens as the modal reads a `pipeline_executions`
  from the URL (`ExchangeExecutions.load_from_param/3`): an exchange of
  another tenant, one the user may not read, or one no pipeline ran on
  opens nothing. The body is the modal's
  (`PipelineExecutionComponents.pipeline_executions_modal_body/1`), its
  DOM ids prefixed `wb-` so they do not repeat the page's.

  Read-only. The links to pipeline editors (each card's Edit, a Call step's
  called pipeline) and the footer's Edit Pipeline open that pipeline's
  editor as a tab after this one (`Workbench.PipelineEditorItem`),
  previewing this exchange: the links through `data-workbench-open`, Edit
  Pipeline as an event here. The modal's `stack_home`, which moves its
  stack entry to the Pipelines page, has nothing to do here.
  """

  use ReactiveProxyWeb, :live_component

  @behaviour ReactiveProxyWeb.Workbench.Item

  require Logger

  import ReactiveProxyWeb.Components.PipelineExecutionComponents,
    only: [pipeline_executions_modal_body: 1]

  alias ReactiveProxy.Pipelines.ExchangeExecutions
  alias ReactiveProxyWeb.Components.PipelineExecutionComponents
  alias ReactiveProxyWeb.Components.PipelineExecutionsModal
  alias ReactiveProxyWeb.Workbench

  @log "Workbench.PipelineExecutionsItem"

  # ---- Item ----------------------------------------------------------------

  @impl ReactiveProxyWeb.Workbench.Item
  def type, do: "pipeline-executions"

  # Its body (`wb-pipeline-executions-*`: the header, the cascade, the
  # changes) has the same DOM ids for every exchange: one is drawn at a
  # time, also with several panes.
  @impl ReactiveProxyWeb.Workbench.Item
  def drawn_once?, do: true

  @impl ReactiveProxyWeb.Workbench.Item
  def valid_id?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl ReactiveProxyWeb.Workbench.Item
  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    case ExchangeExecutions.load_from_param(id, user, tenant_id) do
      {:ok, read} -> {:ok, PipelineExecutionsModal.view(read, user, tenant_id)}
      {:refused, reason} -> {:error, reason}
    end
  end

  @impl ReactiveProxyWeb.Workbench.Item
  def title(%{exchange_id: exchange_id}),
    do: "Executions · " <> String.slice(exchange_id, 0, 8) <> "…"

  @doc """
  The footer button for this tab: Edit Pipeline, on the pipeline the modal's
  Edit Pipeline opens (`PipelineExecutionComponents.edit_target_execution/1`),
  when one still exists. `target` is the item component's element.
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :integer, required: true, doc: "the pane it is in (`Workbench.pane_id/2`)"

  @impl ReactiveProxyWeb.Workbench.Item
  # Called by the Workbench with a plain map, not through HEEx, so it
  # cannot `assign/3`.
  def actions(assigns) do
    ~H"""
    <button
      :if={PipelineExecutionComponents.edit_target_execution(@state.executions)}
      type="button"
      id={Workbench.pane_id("workbench-pipeline-executions-edit", @pane)}
      phx-click="edit_pipeline"
      phx-target={@target}
      class="rp-btn rp-btn-primary w-full sm:w-auto"
    >
      <.icon name="hero-pencil" class="w-4 h-4 mr-1.5" /> Edit Pipeline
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
     |> assign(:state, tab.state)
     |> assign(:tenant_id, tab.tenant_id)
     |> assign(:timezone, assigns[:timezone] || "UTC")
     |> assign(:return_to, assigns[:return_to])}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={Workbench.item_dom_id(@key)} data-workbench-item={@key}>
      <.pipeline_executions_modal_body
        executions={@state.executions}
        changes={@state.changes}
        timezone={@timezone}
        return_to={@return_to}
        id_prefix="wb-"
      />
    </div>
    """
  end

  # Edit Pipeline: the pipeline's editor, previewing this exchange, as a tab
  # after this one, in this tab's tenant.
  @impl Phoenix.LiveComponent
  def handle_event("edit_pipeline", _params, socket) do
    case PipelineExecutionComponents.edit_target_execution(socket.assigns.state.executions) do
      nil ->
        Logger.warning(
          "[#{@log}] edit_pipeline on exchange #{socket.assigns.state.exchange_id}, " <>
            "whose pipelines are all gone; ignored"
        )

        {:noreply, socket}

      execution ->
        key =
          PipelineExecutionComponents.pipeline_workbench_key(
            execution.pipeline.id,
            Map.get(execution, :exchange_id)
          )

        send(self(), {:workbench_open, key, socket.assigns.tenant_id})
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning(
      "[#{@log}] Ignoring #{inspect(event)} (#{inspect(params)}): the Workbench's pipeline " <>
        "executions do not offer it"
    )

    {:noreply, socket}
  end
end
