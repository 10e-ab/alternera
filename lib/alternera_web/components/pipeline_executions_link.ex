defmodule AlterneraWeb.Components.PipelineExecutionsLink do
  @moduledoc """
  How a page opens the pipeline executions of one exchange, which are a
  Workbench tab (`AlterneraWeb.Workbench.PipelineExecutionsItem`): from a
  click (`open_flow/4`, `workbench_key/1`) and from its URL.

  In the URL it is `pipeline_executions=<exchange id>` (spec 066), which the
  monitor's HTTP tab, the Search page and the Pipelines page take. This
  component follows the parameter for them and draws nothing: a value opens
  the tab, and the parameter leaves the URL
  (`AlterneraWeb.Live.Shared.ViewerModalParam`), for which the page that owns
  the URL turns `{:viewer_modal, "pipeline_executions", _}` into a patch. The
  tab reads the exchange as the user and logs a value that opens nothing.

      <.live_component
        module={AlterneraWeb.Components.PipelineExecutionsLink}
        id="http-pipeline-executions-link"
        param={@viewer_params["pipeline_executions"]}
      />
  """

  use AlterneraWeb, :live_component

  alias Alternera.Pipelines.ExchangeExecutions
  alias AlterneraWeb.Components.ExchangeChanges
  alias AlterneraWeb.Live.Shared.ViewerModalParam
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.Workbench

  @param "pipeline_executions"

  @impl true
  def mount(socket), do: {:ok, ViewerModalParam.init(socket)}

  @impl true
  def update(assigns, socket) do
    {param, assigns} = Map.pop(assigns, :param)

    {:ok,
     socket
     |> assign(assigns)
     |> ViewerModalParam.sync(@param, param, &apply_param/2)}
  end

  defp apply_param(socket, nil), do: socket

  defp apply_param(socket, exchange_id) do
    socket
    |> Workbench.open_or_queue(workbench_key(exchange_id))
    |> ViewerModalParam.dismissed(@param)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id} class="hidden"></div>
    """
  end

  @doc """
  What the table's Pipelines badge opens: the flow of the exchange's innermost
  pipeline that still exists (`ExchangeExecutions.innermost_pipeline/3`), on
  Executions with this exchange's execution picked. A row does not know which
  pipeline that is without a read, so it is read here, on the click. With none
  left, or when it cannot be read (logged), the exchange's executions open
  instead.
  """
  @spec open_flow(Phoenix.LiveView.Socket.t(), String.t(), term(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def open_flow(socket, exchange_id, user, tenant_id) do
    key =
      case ExchangeExecutions.innermost_pipeline(exchange_id, user, tenant_id) do
        nil ->
          workbench_key(exchange_id)

        pipeline ->
          FlowComponents.workbench_key(to_string(pipeline.id), exchange_id, tab: :executions)
      end

    Workbench.open_or_queue(socket, key)
  end

  @doc "The Workbench item key of exchange `exchange_id`'s executions."
  @spec workbench_key(String.t()) :: String.t()
  def workbench_key(exchange_id), do: "pipeline-executions:" <> exchange_id

  @doc """
  What the tab shows of an `ExchangeExecutions` read, for `user` in
  `tenant_id`: `%{exchange_id, executions, changes}`, the executions and
  what the pipelines changed (`ExchangeChanges.from_read/4`).
  """
  @spec view(ExchangeExecutions.t(), term(), String.t() | nil) :: map()
  def view(read, user, tenant_id) do
    %{
      exchange_id: read.exchange_id,
      executions: read.executions,
      changes: ExchangeChanges.from_read(read.exchange, read.executions, user, tenant_id)
    }
  end
end
