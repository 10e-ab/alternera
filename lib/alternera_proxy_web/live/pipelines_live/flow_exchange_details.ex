defmodule AlterneraProxyWeb.PipelinesLive.FlowExchangeDetails do
  @moduledoc """
  What came in and what went out on the flow's preview exchange
  (`FlowState.preview`), for the flow's Request and Response ends: the
  exchange's details as the monitor and the Workbench's exchange viewer
  draw them (`HttpExchangeComponents.http_exchange_details/1`), with the
  same masking, peeking and body controls (`Workbench.ExchangeDetails`),
  opened on the request's groups or the response's and the rest folded.

  With `own_response` it shows only the exchange's own response, the one
  before the pipelines' response steps (the response body columns;
  `RewrittenBodyComponents` keeps a rewrite apart, `OriginalResponse` the
  headers a step changed): `:upstream`, the body, for the Upstream step's
  details, whose status and headers are its outputs; `:cache`, the
  status, headers (masked as the details mask them) and body, for a
  response cache's hit, the answer it gave.

  The exchange is read once per exchange, as the viewer in the flow's
  tenant (`Live.Shared.ExchangeDetail.load/3`). The details' create items
  (a test, a pipeline from the exchange) are not offered here; the
  Pipelines group's All steps opens the executions as a Workbench tab.
  """

  use AlterneraProxyWeb, :live_component

  require Logger

  import AlterneraProxyWeb.Components.AlterneraDetailsView,
    only: [body_display: 1, details_kv_list: 1]

  import AlterneraProxyWeb.Components.HttpExchangeComponents, only: [http_exchange_details: 1]

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Proxy.OriginalResponse
  alias AlterneraProxyWeb.Components.HttpExchangeComponents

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
      |> assign_new(:own_response, fn -> nil end)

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
  def render(%{own_response: kind} = assigns) when kind in [:upstream, :cache] do
    assigns =
      assign(assigns,
        # The panel's small type, as the step's recorded entry above.
        fold_class: "text-xs font-medium text-gray-700 dark:text-gray-300",
        head: if(kind == :cache and assigns.exchange, do: own_head(assigns)),
        no_body:
          if(kind == :cache, do: "The answer had no body.", else: "The upstream sent no body.")
      )

    ~H"""
    <%!-- data-place-private: recorded traffic (assets/js/assistant_place.js). --%>
    <div id={@id} class="alternera-flow-exchange text-sm" data-place-private>
      <p :if={@error} class="text-xs text-gray-500 dark:text-gray-400">{@error}</p>
      <%= if @exchange do %>
        <%= if @head do %>
          <%!-- In the type of the Headers and Body labels below. --%>
          <p id={"#{@id}-status"} class="text-xs text-gray-700 dark:text-gray-300">
            <span class="font-medium">Status:</span>
            <span class="tabular-nums">{@head.status}</span>
          </p>
          <%!-- Folded, as the Upstream's headers are among its outputs. --%>
          <.details_kv_list
            :if={@head.headers != %{}}
            items={@head.headers}
            id={"#{@id}-headers"}
            label="Headers"
            region_label="Headers of the answer"
            show_filter_buttons={false}
            fold={:closed}
            fold_class={@fold_class}
          />
        <% end %>
        <.body_display
          :if={HttpExchangeComponents.has_response_body?(@exchange)}
          record={@exchange}
          tenant_id={@tenant_id}
          body_type="response"
          id={"#{@id}-body"}
          body_id={"#{@id}-body-content"}
          target={@myself}
          fold={:open}
          fold_class={@fold_class}
        />
        <p
          :if={not HttpExchangeComponents.has_response_body?(@exchange)}
          id={"#{@id}-no-body"}
          class="text-xs text-gray-500 dark:text-gray-400"
        >
          {@no_body}
        </p>
      <% end %>
    </div>
    """
  end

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

  # The head of the exchange's own response, before the response steps:
  # the headers a step changed are kept as they were (`OriginalResponse`),
  # else the recorded ones are; masked under the tenant's list.
  defp own_head(%{exchange: exchange} = assigns) do
    stored = Map.get(exchange, :original_response) || %{}
    headers = OriginalResponse.headers_of_exchange(exchange) || exchange.response_headers || %{}

    %{
      status: stored["status"] || stored[:status] || exchange.status_code,
      headers:
        Map.new(headers, fn {name, value} ->
          if DataMasker.config_masked_key?(
               to_string(name),
               assigns.masking_enabled,
               assigns.mask_headers
             ),
             do: {name, DataMasker.mask_value()},
             else: {name, value}
        end)
    }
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
