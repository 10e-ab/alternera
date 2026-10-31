defmodule AlterneraProxyWeb.Workbench.ExchangeItem do
  @moduledoc """
  One HTTP exchange as a Workbench item (`AlterneraProxyWeb.Workbench.Item`),
  keyed `"exchange:<exchange id>"`: its details as an expanded row of the
  monitor draws them, in a tab.

  The tab's state is `%{exchange, trace_count, can_replay?}`, read once
  when the tab opens: the exchange as the user in the tab's tenant
  (`ExchangeDetail.load/3`, so one of another tenant, or one they may not
  read, opens nothing), the members of its trace counted as an expanded
  row counts them, and whether Replay is offered (the role that may create
  tests, `TestWriteAccess`, and an exchange of a replayable shape). The
  tab's label is the method and the path; the frame's heading and the
  tab's tooltip are the URL without its query (`heading/1`), which masking
  could hide.

  The body is `HttpExchangeComponents.http_exchange_details/1` with the
  attrs the trace passes for an open member (`Workbench.ExchangeDetails`:
  masking, peek, the write roles), its DOM ids prefixed `wb-exchange-`,
  every group open and collapsing on the client, and without what acts on
  a table (filter buttons, call links and the trace panel, connection Show,
  the Passthrough and file-storage items) or Replay in the row menu. The
  Pipelines group's Show and a test execution's Show open their tabs after
  this one; Edit test, Edit pipeline and the create items open the editors
  as tabs, as in the trace.

  The footer: Show trace, for an exchange whose trace has two or more
  members, opens the trace as a tab after this one; Show in Search moves
  the page behind to Search on the exchange and minimises the Workbench;
  Replay opens the Replay dialog (`Components.ReplayModal`, which
  `WorkbenchLive` hosts over its frame) on the exchange.

  A viewer: a lone exchange tab is centred, as any dialog.
  """

  use AlterneraProxyWeb, :live_component

  @behaviour AlterneraProxyWeb.Workbench.Item

  require Logger

  import AlterneraProxyWeb.Components.HttpExchangeComponents,
    only: [http_exchange_details: 1, display_url: 1, replayable_exchange?: 1]

  alias AlterneraProxy.Proxy.ExchangeTrace
  alias AlterneraProxy.Proxy.TraceContext
  alias AlterneraProxyWeb.Live.Shared.ExchangeDetail
  alias AlterneraProxyWeb.TestWriteAccess
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.ExchangeDetails

  @log "Workbench.ExchangeItem"

  # ---- Item ----------------------------------------------------------------

  @impl AlterneraProxyWeb.Workbench.Item
  def type, do: "exchange"

  @impl AlterneraProxyWeb.Workbench.Item
  def valid_id?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl AlterneraProxyWeb.Workbench.Item
  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    case ExchangeDetail.load(id, user, tenant_id) do
      {:ok, exchange} ->
        {:ok,
         %{
           exchange: exchange,
           trace_count: trace_count(exchange, tenant_id),
           can_replay?:
             replayable_exchange?(exchange) and
               TestWriteAccess.granted?(TestWriteAccess.check(user, tenant_id))
         }}

      {:error, error} ->
        {:error, "not readable in tenant #{tenant_id} (#{inspect(error)})"}
    end
  end

  # The members of the exchange's trace, counted as an expanded row counts
  # them (`ExchangeTrace.count/3` logs a failed count and answers 0).
  defp trace_count(exchange, tenant_id),
    do: ExchangeTrace.count(tenant_id, TraceContext.effective(exchange), around: exchange.id)

  @impl AlterneraProxyWeb.Workbench.Item
  def title(%{exchange: exchange}) do
    path =
      case URI.parse(display_url(exchange.url || "")) do
        %URI{path: path} when path not in [nil, ""] -> path
        _no_path -> "/"
      end

    "#{exchange.method} #{path}"
  end

  @doc "The frame's heading and the tab's tooltip: the method and the URL without its query."
  @impl AlterneraProxyWeb.Workbench.Item
  def heading(%{exchange: exchange}), do: "#{exchange.method} #{display_url(exchange.url || "")}"

  @doc """
  The footer buttons for this tab: Replay (`can_replay?`), Show in Search
  and Show trace (a trace of two or more). `target` is the item
  component's element.
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :integer, required: true, doc: "the pane it is in (`Workbench.pane_id/2`)"

  @impl AlterneraProxyWeb.Workbench.Item
  def actions(assigns) do
    ~H"""
    <%!-- The footer lays its buttons out right to left: Replay, the
         primary one, ends up in the corner. --%>
    <button
      :if={@state.can_replay?}
      type="button"
      id={Workbench.pane_id("workbench-exchange-replay", @pane)}
      phx-click="replay"
      phx-target={@target}
      class="alternera-btn alternera-btn-primary w-full sm:w-auto"
    >
      <.icon name="hero-arrow-path-rounded-square" class="w-4 h-4 mr-1.5" /> Replay
    </button>
    <button
      type="button"
      id={Workbench.pane_id("workbench-exchange-show-in-search", @pane)}
      phx-click="show_in_search"
      phx-target={@target}
      class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
    >
      <.icon name="hero-magnifying-glass" class="w-4 h-4 mr-1.5" /> Show in Search
    </button>
    <button
      :if={@state.trace_count > 1}
      type="button"
      id={Workbench.pane_id("workbench-exchange-show-trace", @pane)}
      phx-click="show_trace"
      phx-target={@target}
      class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
    >
      <.icon name="hero-share" class="w-4 h-4 mr-1.5" /> Show trace ({@state.trace_count})
    </button>
    """
  end

  # ---- Component -----------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab, current_user: user} = assigns
    first? = not Map.has_key?(socket.assigns, :state)

    socket =
      socket
      |> assign(:key, tab.key)
      |> assign(:state, tab.state)
      |> assign(:current_user, user)
      |> assign(:tenant_id, tab.tenant_id)
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:return_to, assigns[:return_to])
      |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))

    {:ok,
     if(first?, do: ExchangeDetails.assign_context(socket, user, tab.tenant_id), else: socket)}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={Workbench.item_dom_id(@key)} data-workbench-item={@key} class="text-sm">
      <.http_exchange_details
        exchange={@state.exchange}
        timezone={@timezone}
        target={@myself}
        dom_id_prefix={@dom_prefix <> "wb-exchange-"}
        show_filter_buttons={false}
        call_links={false}
        page_actions={false}
        {ExchangeDetails.detail_attrs(assigns)}
      />
    </div>
    """
  end

  # Show trace: the exchange's trace as a tab after this one, in this tab's
  # tenant (`Workbench.TraceItem`, which refuses a trace of one).
  @impl Phoenix.LiveComponent
  def handle_event("show_trace", _params, socket) do
    %{state: state, tenant_id: tenant_id} = socket.assigns

    if state.trace_count > 1 do
      send(self(), {:workbench_open, "trace:" <> state.exchange.id, tenant_id})
    else
      Logger.warning(
        "[#{@log}] show_trace on exchange #{state.exchange.id}, which is alone in its " <>
          "trace; ignored"
      )
    end

    {:noreply, socket}
  end

  # Show in Search: the page behind becomes Search on the exchange, in this
  # tab's tenant, and the Workbench minimises so it shows.
  def handle_event("show_in_search", _params, socket) do
    %{state: state, tenant_id: tenant_id} = socket.assigns

    query =
      %{"exchange_id" => state.exchange.id, "tenant_id" => tenant_id}
      |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
      |> URI.encode_query()

    {:noreply, Workbench.navigate(socket, "/search?" <> query, true)}
  end

  # Replay: the Replay dialog on this exchange, over the Workbench, with
  # the masking this tab reads under, as the HTTP tab passes it. The dialog
  # reads the role again when it opens and on every send.
  def handle_event("replay", _params, socket) do
    %{state: state, tenant_id: tenant_id} = socket.assigns

    if state.can_replay? do
      send(
        self(),
        {:workbench_replay,
         %{
           exchange_id: state.exchange.id,
           tenant_id: tenant_id,
           tenant_admin: socket.assigns.can_create_pipeline,
           masking_enabled: socket.assigns.masking_enabled,
           masking_permitted: socket.assigns.masking_permitted,
           mask_headers: socket.assigns.mask_headers,
           mask_query_params: socket.assigns.mask_query_params
         }}
      )
    else
      Logger.warning(
        "[#{@log}] replay on exchange #{state.exchange.id}, which is not offered " <>
          "(role or shape); ignored"
      )
    end

    {:noreply, socket}
  end

  # The Pipelines group's Show that the hook did not catch: a tab of their
  # own, after this one, in this tab's tenant.
  def handle_event("show_pipeline_executions", %{"exchange-id" => id}, socket) do
    if id == socket.assigns.state.exchange.id do
      send(self(), {:workbench_open, "pipeline-executions:" <> id, socket.assigns.tenant_id})
    else
      Logger.warning(
        "[#{@log}] show_pipeline_executions for #{inspect(id)} on exchange " <>
          "#{socket.assigns.state.exchange.id}; ignored"
      )
    end

    {:noreply, socket}
  end

  # What the details send (peeking, a body's controls, the row menu's
  # create items): `Workbench.ExchangeDetails`, on the exchange in the tab.
  def handle_event(event, params, socket) do
    opts = %{log: @log, exchange: &exchange_of(socket, &1)}

    case ExchangeDetails.handle_event(event, params, socket, opts) do
      {:noreply, socket} ->
        {:noreply, socket}

      :unhandled ->
        Logger.warning(
          "[#{@log}] Ignoring #{inspect(event)} (#{inspect(params)}): the Workbench's " <>
            "exchange does not offer it"
        )

        {:noreply, socket}
    end
  end

  defp exchange_of(socket, record_id) do
    exchange = socket.assigns.state.exchange
    if to_string(exchange.id) == record_id, do: exchange
  end
end
