defmodule AlterneraProxyWeb.PipelinesLive.FlowExchangeDetails do
  @moduledoc """
  What came in and what went out on the flow's preview exchange
  (`FlowState.preview`), for the flow's Request and Response ends: the
  exchange's details as the monitor and the Workbench's exchange viewer
  draw them (`HttpExchangeComponents.http_exchange_details/1`), with the
  same masking, peeking and body controls (`Workbench.ExchangeDetails`),
  opened on the request's groups or the response's and the rest folded.

  The exchange is read once per exchange, as the viewer in the flow's
  tenant (`Live.Shared.ExchangeDetail.load/3`). The details' create items
  (a test, a pipeline from the exchange) are not offered here; the
  Pipelines group's All steps opens the executions as a Workbench tab.
  """

  use AlterneraProxyWeb, :live_component

  require Logger

  import AlterneraProxyWeb.Components.HttpExchangeComponents, only: [http_exchange_details: 1]

  alias AlterneraProxyWeb.Components.HttpExchangeDetailsGroups
  alias AlterneraProxyWeb.Live.Shared.ExchangeDetail
  alias AlterneraProxyWeb.Workbench.ExchangeDetails

  @log "PipelinesLive.FlowExchangeDetails"
  @open %{request: ["request", "req_content"], response: ["response", "resp_content"]}

  @impl true
  def mount(socket), do: {:ok, assign(socket, exchange: nil, read_id: nil, error: nil)}

  @impl true
  def update(assigns, socket) do
    first? = not Map.has_key?(socket.assigns, :tenant_id)

    socket =
      socket
      |> assign(assigns)
      |> assign_new(:return_to, fn -> nil end)

    socket =
      if first?,
        do: ExchangeDetails.assign_context(socket, assigns.current_user, assigns.tenant_id),
        else: socket

    {:ok, read(socket)}
  end

  defp read(%{assigns: %{exchange_id: id, read_id: id}} = socket), do: socket

  defp read(%{assigns: %{exchange_id: id}} = socket) do
    case ExchangeDetail.load(id, socket.assigns.current_user, socket.assigns.tenant_id) do
      {:ok, exchange} ->
        assign(socket, exchange: exchange, read_id: id, error: nil)

      {:error, error} ->
        Logger.warning("[#{@log}] exchange #{id} not read: #{inspect(error)}")

        assign(socket,
          exchange: nil,
          read_id: id,
          error: "The exchange is no longer stored, or you may not read it."
        )
    end
  end

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        collapsed: HttpExchangeDetailsGroups.all() -- Map.fetch!(@open, assigns.side),
        attrs:
          assigns
          |> ExchangeDetails.detail_attrs()
          |> Map.merge(%{can_create_test: false, can_create_pipeline: false})
      )

    ~H"""
    <%!-- data-place-private: recorded traffic (assets/js/assistant_place.js). --%>
    <div id={@id} class="alternera-flow-exchange text-sm" data-side={@side} data-place-private>
      <p :if={@error} class="text-xs text-gray-500 dark:text-gray-400">{@error}</p>
      <.http_exchange_details
        :if={@exchange}
        exchange={@exchange}
        timezone={Map.get(@current_user, :timezone) || "UTC"}
        target={@myself}
        dom_id_prefix={"#{@id}-"}
        show_filter_buttons={false}
        call_links={false}
        page_actions={false}
        row_actions={false}
        collapsed_groups={@collapsed}
        {@attrs}
      />
    </div>
    """
  end

  # The Pipelines group's All steps the Workbench hook did not catch (no
  # Workbench, the flow page): nothing to open it in here.
  @impl true
  def handle_event("show_pipeline_executions", params, socket) do
    Logger.info("[#{@log}] show_pipeline_executions outside the Workbench: #{inspect(params)}")
    {:noreply, socket}
  end

  # Peeking and a body's controls: `Workbench.ExchangeDetails`, on the
  # exchange shown.
  def handle_event(event, params, socket) do
    opts = %{log: @log, exchange: &exchange_of(socket, &1)}

    case ExchangeDetails.handle_event(event, params, socket, opts) do
      {:noreply, socket} ->
        {:noreply, socket}

      :unhandled ->
        Logger.warning(
          "[#{@log}] Ignoring #{inspect(event)} (#{inspect(params)}): the flow's exchange " <>
            "does not offer it"
        )

        {:noreply, socket}
    end
  end

  defp exchange_of(socket, record_id) do
    case socket.assigns.exchange do
      %{id: id} = exchange -> if to_string(id) == record_id, do: exchange
      nil -> nil
    end
  end
end
