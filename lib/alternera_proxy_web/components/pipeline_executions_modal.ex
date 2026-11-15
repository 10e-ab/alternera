defmodule AlterneraProxyWeb.Components.PipelineExecutionsModal do
  @moduledoc """
  The Pipeline Executions modal: every pipeline execution recorded for one
  exchange, with what the pipelines changed on it. The monitor's HTTP tab,
  the Search page and the Pipelines page show it.

  The modal is a viewer modal (spec 066): its URL parameter is
  `pipeline_executions`, the exchange it lists. This component is the side
  that shows it (`AlterneraProxyWeb.Live.Shared.ViewerModalParam`); the page
  that owns the URL turns its `{:viewer_modal, "pipeline_executions", _}`
  messages into patches.

      <.live_component
        module={AlterneraProxyWeb.Components.PipelineExecutionsModal}
        id="http-pipeline-executions-modal"
        param={@viewer_params["pipeline_executions"]}
        current_user={@current_user}
        tenant_id={@tenant_id}
        timezone={@timezone}
        return_to={@return_to}
        relocate
      />

  `id` is the modal's DOM id. `param` is the parameter's current value in the
  URL (`nil` for none): a change opens the modal on that exchange or closes
  it, and a value that opens nothing is refused and leaves the URL.

  Its home is the Pipelines page (`/pipelines?pipeline_executions=<id>`),
  where it and the pipeline editor are served by one LiveView, so moving
  between them is a live patch. Elsewhere `relocate` is set: the modal's
  stack entry moves home (`alternera_modal`'s `stack_home`) when Edit opens
  the editor, and Edit's `return_to` is that home URL, so closing the editor
  patches back to this modal instead of mounting the page it came from.
  `stack_patch` is the route patterns of the page it is on
  (`AlterneraProxyWeb.Live.Shared.ModalEditorNav.live_paths/1`).

  A click opens it with `send_update/3` and `:open` set to an exchange id:

      send_update(AlterneraProxyWeb.Components.PipelineExecutionsModal,
        id: "http-pipeline-executions-modal",
        open: exchange_id
      )

  The table's Pipelines badge goes to the pipeline's flow and comes here only
  when no pipeline of the exchange exists any more (`open_flow/5`).

  The modal's Close button, Escape and the backdrop close it here.

  With the Workbench on (`AlterneraProxyWeb.Workbench`), the modal does not
  open: a click and a `pipeline_executions` in the URL open the exchange's
  executions as a Workbench tab instead
  (`AlterneraProxyWeb.Workbench.PipelineExecutionsItem`, which draws the same
  body from `view/3`), and the parameter leaves the URL.
  """

  use AlterneraProxyWeb, :live_component

  require Logger

  import AlterneraProxyWeb.NotificationHelpers, only: [notify_error: 2]
  import AlterneraProxyWeb.AlterneraCoreComponents, only: [alternera_modal: 1]

  import AlterneraProxyWeb.Components.PipelineExecutionComponents,
    only: [pipeline_executions_modal_body: 1]

  alias AlterneraProxy.Pipelines.ExchangeExecutions
  alias AlterneraProxyWeb.Components.ExchangeChanges
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents
  alias AlterneraProxyWeb.Live.Shared.ViewerModalParam
  alias AlterneraProxyWeb.PipelinesLive.FlowComponents
  alias AlterneraProxyWeb.Workbench

  @param "pipeline_executions"

  @impl true
  def mount(socket) do
    {:ok,
     socket
     # nil when closed, else `%{exchange_id, executions, changes}`.
     |> assign(:modal, nil)
     |> ViewerModalParam.init()}
  end

  @impl true
  # A click: the page puts the exchange in the URL as `pipeline_executions`,
  # adding a history entry, so Back closes the modal. With the Workbench on,
  # a Workbench tab instead (which reads the executions and logs what does
  # not open); the button names its item for the Workbench, so this is the
  # click it did not catch.
  def update(%{open: exchange_id}, socket) do
    if Workbench.enabled?() do
      {:ok, Workbench.open_or_queue(socket, workbench_key(exchange_id))}
    else
      open_on_click(socket, exchange_id)
    end
  end

  def update(assigns, socket) do
    {param, assigns} = Map.pop(assigns, :param)

    {:ok,
     socket
     |> assign_new(:relocate, fn -> false end)
     |> assign_new(:stack_patch, fn -> [] end)
     |> assign(assigns)
     |> ViewerModalParam.sync(@param, param, &apply_param/2)}
  end

  @doc """
  What the table's Pipelines badge opens, from the event handler of the page
  that holds modal `modal_id`: the flow of the exchange's innermost pipeline
  that still exists (`ExchangeExecutions.innermost_pipeline/3`), on Executions
  with this exchange's execution picked, as a Workbench tab with the Workbench
  on. A row does not know which pipeline that is without a read, so it is
  read here, on the click. With none left, or when it cannot be read (logged),
  the exchange's executions open instead, as the `open` update does.
  """
  @spec open_flow(Phoenix.LiveView.Socket.t(), String.t(), String.t(), term(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def open_flow(socket, modal_id, exchange_id, user, tenant_id) do
    case ExchangeExecutions.innermost_pipeline(exchange_id, user, tenant_id) do
      nil ->
        send_update(__MODULE__, id: modal_id, open: exchange_id)
        socket

      pipeline ->
        follow_flow(socket, pipeline, exchange_id)
    end
  end

  defp follow_flow(socket, pipeline, exchange_id) do
    id = to_string(pipeline.id)

    if Workbench.enabled?() do
      key = FlowComponents.workbench_key(id, exchange_id, tab: :executions)
      Workbench.open_or_queue(socket, key)
    else
      path =
        FlowComponents.flow_path(id, exchange_id,
          tenant_id: pipeline.tenant_id,
          tab: :executions
        )

      push_navigate(socket, to: path)
    end
  end

  @doc "The Workbench item key of exchange `exchange_id`'s executions."
  @spec workbench_key(String.t()) :: String.t()
  def workbench_key(exchange_id), do: "pipeline-executions:" <> exchange_id

  defp open_on_click(socket, exchange_id) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case ExchangeExecutions.load(exchange_id, user, tenant_id) do
      {:ok, read} ->
        {:ok,
         socket
         |> assign(:modal, modal(read, socket))
         |> ViewerModalParam.opened(@param, exchange_id)}

      {:error, error} ->
        Logger.error(
          "Failed to load pipeline executions for exchange #{exchange_id}: #{inspect(error)}"
        )

        {:ok, notify_error(socket, "Failed to load pipeline executions")}
    end
  end

  @impl true
  def handle_event("close", _params, socket) do
    {:noreply, socket |> assign(:modal, nil) |> ViewerModalParam.closed(@param)}
  end

  defp apply_param(socket, nil), do: assign(socket, :modal, nil)

  defp apply_param(socket, id) do
    case socket.assigns.modal do
      %{exchange_id: ^id} -> socket
      _other -> open_from_param(socket, id)
    end
  end

  # With the Workbench on, the exchange's executions open there (a tab, not
  # in the URL) and `pipeline_executions` leaves the URL, as the monitor's
  # `trace` does.
  defp open_from_param(socket, value) do
    if Workbench.enabled?() do
      socket
      |> assign(:modal, nil)
      |> Workbench.open_or_queue(workbench_key(value))
      |> ViewerModalParam.dismissed(@param)
    else
      open_modal_from_param(socket, value)
    end
  end

  # The modal from the URL (a reload, a remount, Back or Forward, a link).
  # The exchange is read first, as the user, so one of another tenant or one
  # they may not read opens nothing and says nothing about it; an exchange
  # no pipeline ran on has nothing to list and opens nothing either.
  defp open_modal_from_param(socket, value) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case ExchangeExecutions.load_from_param(value, user, tenant_id) do
      {:ok, read} ->
        assign(socket, :modal, modal(read, socket))

      {:refused, reason} ->
        socket
        |> assign(:modal, nil)
        |> ViewerModalParam.refused(@param, value, reason)
    end
  end

  defp modal(read, socket), do: view(read, socket.assigns.current_user, socket.assigns.tenant_id)

  @doc """
  What the modal shows of an `ExchangeExecutions` read, for `user` in
  `tenant_id`: `%{exchange_id, executions, changes}`, the executions and
  what the pipelines changed (`ExchangeChanges.from_read/4`). The Workbench's
  Pipeline Executions tab keeps the same map.
  """
  @spec view(ExchangeExecutions.t(), term(), String.t() | nil) :: map()
  def view(read, user, tenant_id) do
    %{
      exchange_id: read.exchange_id,
      executions: read.executions,
      changes: ExchangeChanges.from_read(read.exchange, read.executions, user, tenant_id)
    }
  end

  # The Pipelines page URL of the open modal (see the moduledoc).
  defp home_url(exchange_id), do: "/pipelines?" <> URI.encode_query(%{@param => exchange_id})

  # `stack_home`, and where the modal's links come back to: its home when
  # relocated, else the page it is on.
  defp links(%{relocate: true, modal: %{exchange_id: id}}), do: {home_url(id), home_url(id)}
  defp links(assigns), do: {nil, assigns[:return_to]}

  @impl true
  def render(assigns) do
    {stack_home, links_return_to} = links(assigns)

    assigns =
      assigns
      |> assign(:stack_home, stack_home)
      |> assign(:links_return_to, links_return_to)

    ~H"""
    <div class="contents">
      <.alternera_modal
        :if={@modal}
        id={@id}
        title="Pipeline Executions"
        size="full"
        on_cancel="close"
        on_cancel_target={@myself}
        stack_key={"executions:#{@modal.exchange_id}"}
        stack_title={"Executions · #{String.slice(@modal.exchange_id, 0, 8)}…"}
        stack_param="pipeline_executions"
        stack_home={@stack_home}
        stack_patch={@stack_patch}
      >
        <:body>
          <.pipeline_executions_modal_body
            executions={@modal.executions}
            changes={@modal.changes}
            timezone={@timezone}
            return_to={@links_return_to}
            viewer={@current_user}
          />
        </:body>
        <:actions>
          <% edit_pipeline_execution =
            PipelineExecutionComponents.edit_target_execution(@modal.executions) %>
          <%!-- The pipeline: its flow, where it is edited, previewing this
                exchange (a Workbench tab with the Workbench on). --%>
          <.link
            :if={edit_pipeline_execution}
            navigate={
              FlowComponents.flow_path(
                edit_pipeline_execution.pipeline.id,
                Map.get(edit_pipeline_execution, :exchange_id),
                tenant_id: edit_pipeline_execution.pipeline.tenant_id,
                tab: :executions
              )
            }
            id={"#{@id}-edit"}
            data-workbench-open={
              FlowComponents.workbench_key(
                edit_pipeline_execution.pipeline.id,
                Map.get(edit_pipeline_execution, :exchange_id),
                tab: :executions
              )
            }
            class="alternera-btn alternera-btn-primary w-full sm:w-auto"
          >
            <.icon name="hero-rectangle-group" class="w-4 h-4 mr-1.5" /> View pipeline
          </.link>
          <button
            type="button"
            phx-click="close"
            phx-target={@myself}
            class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
          >
            Close
          </button>
        </:actions>
      </.alternera_modal>
    </div>
    """
  end
end
