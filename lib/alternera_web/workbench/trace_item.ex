defmodule AlterneraWeb.Workbench.TraceItem do
  @moduledoc """
  The trace as a Workbench item (`AlterneraWeb.Workbench.Item`), keyed
  `"trace:<exchange id>"`: what the monitor's trace modal shows (feature
  054), in a tab.

  The tab's state is the modal map of `AlterneraWeb.Live.Shared.TraceMembers`,
  read once when the tab opens (the exchange as the user in the tab's
  tenant, its trace counted, its members read) and kept while the tab is
  open, members already opened included, so switching back to the tab reads
  nothing.

  The component draws `HttpExchangeComponents.trace_modal_body/1` with the
  attrs the HTTP tab passes, computed here for the tab's user and tenant as
  the monitor computes them: the masking lists, the peek permission
  (`MaskingReveal`), the test and pipeline write roles
  (`Workbench.ExchangeDetails`, shared with the exchange viewer, which also
  handles the events an open member's details send). A member's Open opens
  that exchange as a tab after this one (`Workbench.ExchangeItem`); "Show
  all N in the table" moves the page behind to `/monitor` with the trace
  filter. The row menu's Create test opens the test editor as a tab after
  this one (`Workbench.TestEditorItem`), and Create pipeline a new
  pipeline's flow (`Workbench.PipelineFlowItem`). What would act on a monitor tab
  that may not be there (ignore a host, file storage, extract a
  certificate) is left out.

  A member's Pipelines group keeps its Show and All steps
  (`pipeline_executions_show`), which the monitor's modal hides: Show opens
  the flow of the member's innermost pipeline, and All steps the member's
  pipeline executions, as a tab after this one, as a member's test execution
  Show does (all are `data-workbench-open` links the hook catches; an All
  steps click it did not catch arrives here as `show_pipeline_executions`).

  Peeked values live in this component and go with it: switching tabs draws
  every value masked again.
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  import AlterneraWeb.Components.HttpExchangeComponents, only: [trace_modal_body: 1]

  alias Alternera.Proxy.TraceContext
  alias AlterneraWeb.Live.Shared.MaskingReveal
  alias AlterneraWeb.Live.Shared.TraceMembers
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ExchangeDetails

  @log "Workbench.TraceItem"

  # ---- Item ----------------------------------------------------------------

  @impl AlterneraWeb.Workbench.Item
  def type, do: "trace"

  @impl AlterneraWeb.Workbench.Item
  def valid_id?(id), do: match?({:ok, _uuid}, Ecto.UUID.cast(id))

  @impl AlterneraWeb.Workbench.Item
  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    case TraceMembers.open(user, tenant_id, id) do
      {:ok, modal} -> {:ok, modal}
      {:refused, reason} -> {:error, refusal(reason, tenant_id)}
    end
  end

  @impl AlterneraWeb.Workbench.Item
  def title(%{trace_hex: hex}), do: "Trace · " <> String.slice(hex, 0, 8) <> "…"

  defp refusal(:error, _tenant_id), do: "not an exchange id"

  defp refusal({:error, error}, tenant_id),
    do: "not readable in tenant #{tenant_id} (#{inspect(error)})"

  defp refusal(count, _tenant_id) when is_integer(count), do: "the exchange is alone in its trace"

  @doc """
  The buttons the Workbench floats in its frame's corner for this tab:
  the one that filters the table (`TraceMembers.table_label/1`), for a trace
  over the members limit. `target` is the item component's element.
  """
  attr :state, :map, required: true
  attr :target, :string, required: true
  attr :pane, :integer, required: true, doc: "the pane it is in (`Workbench.pane_id/2`)"

  @impl AlterneraWeb.Workbench.Item
  def actions(assigns) do
    ~H"""
    <button
      :if={Map.get(@state, :more?, false)}
      type="button"
      id={Workbench.pane_id("workbench-trace-show-all", @pane)}
      phx-click="show_trace"
      phx-value-trace={@state.trace_hex}
      phx-target={@target}
      class="alternera-btn alternera-btn-primary w-full sm:w-auto"
    >
      <.icon name="hero-funnel" class="w-4 h-4 mr-1.5" /> {TraceMembers.table_label(@state)}
    </button>
    """
  end

  # ---- Component -----------------------------------------------------------

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    %{tab: tab, current_user: user} = assigns
    first? = not Map.has_key?(socket.assigns, :modal)

    socket =
      socket
      |> assign(:key, tab.key)
      |> assign(:modal, tab.state)
      |> assign(:current_user, user)
      |> assign(:tenant_id, tab.tenant_id)
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:return_to, assigns[:return_to] || ~p"/monitor")
      |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))

    {:ok,
     if(first?, do: ExchangeDetails.assign_context(socket, user, tab.tenant_id), else: socket)}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <%!-- data-place-private: recorded traffic (assets/js/assistant_place.js). --%>
    <div
      id={AlterneraWeb.Workbench.item_dom_id(@key)}
      data-workbench-item={@key}
      data-place-private
    >
      <.trace_modal_body
        modal={@modal}
        timezone={@timezone}
        target={@myself}
        detail_attrs={ExchangeDetails.detail_attrs(assigns)}
        dom_prefix={@dom_prefix}
      />
      {ExchangeDetails.owner_choice(assigns)}
    </div>
    """
  end

  # A member's line: its details open under it, or close again. The first
  # opening reads the member (`TraceMembers.expand/4`); the state goes back
  # to the Workbench so the tab keeps it.
  @impl Phoenix.LiveComponent
  def handle_event("toggle_trace_member", %{"id" => id}, socket) do
    %{modal: modal} = socket.assigns

    if TraceMembers.member?(modal, id) do
      socket =
        if TraceMembers.expanded?(modal, id) do
          socket
          |> MaskingReveal.forget_row(id)
          |> put_modal(TraceMembers.collapse(modal, id))
        else
          reader = {socket.assigns.current_user, socket.assigns.tenant_id}
          put_modal(socket, TraceMembers.expand(modal, id, reader, @log))
        end

      {:noreply, socket}
    else
      Logger.warning(
        "[#{@log}] toggle_trace_member for #{inspect(id)}, which is not a member of " <>
          "trace #{inspect(modal[:trace_hex])}; ignored"
      )

      {:noreply, socket}
    end
  end

  # A member's Open: the member as an exchange tab of its own
  # (`Workbench.ExchangeItem`), after this one, in this tab's tenant. The
  # page behind stays as it is.
  def handle_event("show_parent_exchange", %{"id" => id}, socket) do
    if TraceMembers.member?(socket.assigns.modal, id) do
      send(self(), {:workbench_open, "exchange:" <> id, socket.assigns.tenant_id})
    else
      Logger.warning(
        "[#{@log}] show_parent_exchange for #{inspect(id)}, which is not a member of " <>
          "trace #{inspect(socket.assigns.modal[:trace_hex])}; ignored"
      )
    end

    {:noreply, socket}
  end

  # The button of `actions/1`: the page behind becomes the monitor's HTTP tab
  # with `TraceMembers.table_filter/3`'s filter, under its chip.
  def handle_event("show_trace", %{"trace" => trace}, socket) do
    case TraceContext.from_input(trace) do
      {:ok, trace_id} ->
        filter = TraceMembers.table_filter(socket.assigns.modal, trace_id, socket.assigns)
        href = monitor_href(socket, filter)
        {:noreply, Workbench.navigate(socket, href, false)}

      :error ->
        Logger.warning("[#{@log}] show_trace with a malformed trace: #{inspect(trace)}")
        {:noreply, socket}
    end
  end

  # A member's All steps that the hook did not catch: a tab
  # of their own, after this one, in this tab's tenant.
  def handle_event("show_pipeline_executions", %{"exchange-id" => id}, socket) do
    if TraceMembers.member?(socket.assigns.modal, id) do
      send(self(), {:workbench_open, "pipeline-executions:" <> id, socket.assigns.tenant_id})
    else
      Logger.warning(
        "[#{@log}] show_pipeline_executions for #{inspect(id)}, which is not a member of " <>
          "trace #{inspect(socket.assigns.modal[:trace_hex])}; ignored"
      )
    end

    {:noreply, socket}
  end

  # What an open member's details send (peeking, a body's controls, the
  # row menu's create items): `Workbench.ExchangeDetails`, on the member
  # already read into the tab.
  def handle_event(event, params, socket) do
    opts = %{log: @log, exchange: &member_detail(socket, &1)}

    case ExchangeDetails.handle_event(event, params, socket, opts) do
      {:noreply, socket} -> {:noreply, socket}
      :unhandled -> refuse(event, params, socket)
    end
  end

  defp refuse(event, params, socket) do
    Logger.warning(
      "[#{@log}] Ignoring #{inspect(event)} (#{inspect(params)}): the Workbench's trace " <>
        "does not offer it"
    )

    {:noreply, socket}
  end

  defp put_modal(socket, modal) do
    send(self(), {:workbench_item_state, socket.assigns.key, modal})
    assign(socket, :modal, modal)
  end

  # The monitor's HTTP tab with `filters`, in the tab's tenant.
  defp monitor_href(socket, filters) do
    params =
      filters
      |> Map.put("monitor_tab", "http")
      |> then(fn p ->
        if socket.assigns.tenant_id,
          do: Map.put(p, "tenant_id", socket.assigns.tenant_id),
          else: p
      end)

    "/monitor?" <> URI.encode_query(params)
  end

  # A member read into the tab, by its id, or nil.
  defp member_detail(socket, record_id) do
    case Map.get(socket.assigns.modal[:details] || %{}, record_id) do
      %{} = exchange -> exchange
      _not_open -> nil
    end
  end
end
