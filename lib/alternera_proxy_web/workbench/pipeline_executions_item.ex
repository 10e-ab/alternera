defmodule AlterneraProxyWeb.Workbench.PipelineExecutionsItem do
  @moduledoc """
  An exchange's pipeline executions as a Workbench item
  (`AlterneraProxyWeb.Workbench.Item`), keyed
  `"pipeline-executions:<exchange id>"`: what the Pipeline Executions modal
  (`AlterneraProxyWeb.Components.PipelineExecutionsModal`) shows, in a tab.

  The tab's state is the modal's map (`PipelineExecutionsModal.view/3`),
  read once when the tab opens as the modal reads a `pipeline_executions`
  from the URL (`ExchangeExecutions.load_from_param/3`): an exchange of
  another tenant, one the user may not read, or one no pipeline ran on
  opens nothing. The body is the modal's
  (`PipelineExecutionComponents.pipeline_executions_modal_body/1`), its
  DOM ids prefixed `wb-` so they do not repeat the page's.

  Read-only. The links to the pipelines (each card's Pipeline, a Call
  step's called pipeline) and the footer's View pipeline open that
  pipeline's flow as a tab after this one (`Workbench.PipelineFlowItem`),
  previewing this exchange: the links through `data-workbench-open`, View
  pipeline as an event here. The modal's `stack_home`, which moves its
  stack entry to the Pipelines page, has nothing to do here.
  """

  use AlterneraProxyWeb, :live_component

  @behaviour AlterneraProxyWeb.Workbench.Item

  require Logger

  import AlterneraProxyWeb.Components.PipelineExecutionComponents,
    only: [pipeline_executions_modal_body: 1]

  alias AlterneraProxy.Pipelines.ExchangeExecutions
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents
  alias AlterneraProxyWeb.Components.PipelineExecutionsModal
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents
  alias AlterneraProxyWeb.Workbench

  @log "Workbench.PipelineExecutionsItem"

  # ---- Item ----------------------------------------------------------------

  @impl AlterneraProxyWeb.Workbench.Item
  def type, do: "pipeline-executions"

  @impl AlterneraProxyWeb.Workbench.Item
  def valid_id?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl AlterneraProxyWeb.Workbench.Item
  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    case ExchangeExecutions.load_from_param(id, user, tenant_id) do
      {:ok, read} -> {:ok, PipelineExecutionsModal.view(read, user, tenant_id)}
      {:refused, reason} -> {:error, reason}
    end
  end

  @impl AlterneraProxyWeb.Workbench.Item
  def title(%{exchange_id: exchange_id}),
    do: "Executions · " <> String.slice(exchange_id, 0, 8) <> "…"

  @doc """
  The footer button for this tab: View pipeline, on the pipeline the modal's
  View pipeline opens (`PipelineExecutionComponents.edit_target_execution/1`),
  when one still exists. `target` is the item component's element.
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :integer, required: true, doc: "the pane it is in (`Workbench.pane_id/2`)"

  @impl AlterneraProxyWeb.Workbench.Item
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
      class="alternera-btn alternera-btn-primary w-full sm:w-auto"
    >
      <.icon name="hero-rectangle-group" class="w-4 h-4 mr-1.5" /> View pipeline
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
     |> assign(:current_user, assigns[:current_user])
     |> assign(:timezone, assigns[:timezone] || "UTC")
     |> assign(:return_to, assigns[:return_to])
     |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <%!-- data-place-private: recorded traffic (assets/js/assistant_place.js). --%>
    <div id={Workbench.item_dom_id(@key)} data-workbench-item={@key} data-place-private>
      <.pipeline_executions_modal_body
        executions={@state.executions}
        changes={@state.changes}
        timezone={@timezone}
        return_to={@return_to}
        id_prefix={@dom_prefix <> "wb-"}
        viewer={@current_user}
      />
    </div>
    """
  end

  # View pipeline: the pipeline's flow, previewing this exchange, as a tab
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
          FlowComponents.workbench_key(execution.pipeline.id, Map.get(execution, :exchange_id),
            tab: :executions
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
