defmodule ReactiveProxyWeb.Components.PipelineExecutionsModal do
  @moduledoc """
  The Pipeline Executions modal: every pipeline execution recorded for one
  exchange, with what the pipelines changed on it. The monitor's HTTP tab,
  the Search page and the Pipelines page show it.

  The modal is a viewer modal (spec 066): its URL parameter is
  `pipeline_executions`, the exchange it lists. This component is the side
  that shows it (`ReactiveProxyWeb.Live.Shared.ViewerModalParam`); the page
  that owns the URL turns its `{:viewer_modal, "pipeline_executions", _}`
  messages into patches.

      <.live_component
        module={ReactiveProxyWeb.Components.PipelineExecutionsModal}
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
  stack entry moves home (`reactive_modal`'s `stack_home`) when Edit opens
  the editor, and Edit's `return_to` is that home URL, so closing the editor
  patches back to this modal instead of mounting the page it came from.
  `stack_patch` is the route patterns of the page it is on
  (`ReactiveProxyWeb.Live.Shared.ModalEditorNav.live_paths/1`).

  A click opens it with `send_update/3` and `:open` set to an exchange id:

      send_update(ReactiveProxyWeb.Components.PipelineExecutionsModal,
        id: "http-pipeline-executions-modal",
        open: exchange_id
      )

  The modal's Close button, Escape and the backdrop close it here.
  """

  use ReactiveProxyWeb, :live_component

  require Logger

  import ReactiveProxyWeb.NotificationHelpers, only: [notify_error: 2]
  import ReactiveProxyWeb.ReactiveCoreComponents, only: [reactive_modal: 1]

  import ReactiveProxyWeb.Components.PipelineExecutionComponents,
    only: [pipeline_executions_modal_body: 1]

  alias ReactiveProxy.Pipelines.ExchangeExecutions
  alias ReactiveProxyWeb.Components.ExchangeChanges
  alias ReactiveProxyWeb.Components.PipelineExecutionComponents
  alias ReactiveProxyWeb.Live.Shared.ViewerModalParam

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
  # adding a history entry, so Back closes the modal.
  def update(%{open: exchange_id}, socket) do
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

  def update(assigns, socket) do
    {param, assigns} = Map.pop(assigns, :param)

    {:ok,
     socket
     |> assign_new(:relocate, fn -> false end)
     |> assign_new(:stack_patch, fn -> [] end)
     |> assign(assigns)
     |> ViewerModalParam.sync(@param, param, &apply_param/2)}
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

  # The modal from the URL (a reload, a remount, Back or Forward, a link).
  # The exchange is read first, as the user, so one of another tenant or one
  # they may not read opens nothing and says nothing about it; an exchange
  # no pipeline ran on has nothing to list and opens nothing either.
  defp open_from_param(socket, value) do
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

  defp modal(read, socket) do
    %{
      exchange_id: read.exchange_id,
      executions: read.executions,
      changes:
        ExchangeChanges.from_read(
          read.exchange,
          read.executions,
          socket.assigns.current_user,
          socket.assigns.tenant_id
        )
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
      <.reactive_modal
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
          />
        </:body>
        <:actions>
          <% edit_pipeline_execution =
            PipelineExecutionComponents.edit_target_execution(@modal.executions) %>
          <%!-- `data-return-to-current` (live_link_urls.js): `return_to` is the
                URL as it is when Edit is clicked, `pipeline_executions`
                included, so the editor stacks on top of this modal; the
                `ModalStack` hook rewrites it to `stack_home` when set. --%>
          <.link
            :if={edit_pipeline_execution}
            navigate={
              PipelineExecutionComponents.pipeline_edit_path(
                edit_pipeline_execution.pipeline.id,
                edit_pipeline_execution.pipeline.tenant_id,
                @links_return_to,
                Map.get(edit_pipeline_execution, :exchange_id)
              )
            }
            id={"#{@id}-edit"}
            data-return-to-current
            class="rp-btn rp-btn-primary w-full sm:w-auto"
          >
            <.icon name="hero-pencil" class="w-4 h-4 mr-1.5" /> Edit Pipeline
          </.link>
          <button
            type="button"
            phx-click="close"
            phx-target={@myself}
            class="rp-btn rp-btn-secondary w-full sm:w-auto"
          >
            Close
          </button>
        </:actions>
      </.reactive_modal>
    </div>
    """
  end
end
