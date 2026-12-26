defmodule AlterneraWeb.Workbench.FlowBatchItem do
  @moduledoc """
  Many recorded requests run through one pipeline, as a Workbench item
  (`AlterneraWeb.Workbench.Item`), keyed
  `"flow-compare-many:<pipeline id>:<exchange id>"`: the exchange says which host
  the requests came in at. **Compare more requests** on the tab of one request
  (`Workbench.FlowCompareItem`) opens it.

  `Testing.FlowBatch` picks the newest requests there that the pipeline's
  conditions match, runs them and adds up the differences: one that many
  requests share is one row with a count, which opens to the requests. A
  request opens in its own tab, compared with the same pipeline.

  The component starts a run when it draws a tab whose state says `:queued`, as
  a task of its own that goes on while another tab is in front: it tells the
  Workbench how far it is and what came out, and `handle_info/3` puts that in
  the state. Each run has a number, so that nothing of an earlier one is taken
  for the present one's. A run ends early when the page is gone. The state keeps
  masked rows, not exchanges.

  For those who may write pipelines.
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.DataMasker
  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.Private
  alias Alternera.Testing.FlowBatch
  alias Alternera.Testing.PipelineTests
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.FlowCompareItem
  alias AlterneraWeb.Workbench.FlowComparison

  @log "Workbench.FlowBatchItem"

  @limits [20, 100, 500]
  @default_limit 100

  # The most requests listed at once; the counts are of all of them.
  @listed 100

  @shows [all: "All", different: "Different", not_compared: "Not compared", same: "Same"]

  @doc "The tab's key: `pipeline_id` against the requests at the host of `exchange_id`."
  @spec workbench_key(String.t(), String.t()) :: String.t()
  def workbench_key(pipeline_id, exchange_id),
    do: "flow-compare-many:#{pipeline_id}:#{exchange_id}"

  # ---- Item ----------------------------------------------------------------

  @impl AlterneraWeb.Workbench.Item
  def type, do: "flow-compare-many"

  @impl AlterneraWeb.Workbench.Item
  def valid_id?(id), do: match?({:ok, _pipeline, _exchange}, parse_id(id))

  defp parse_id(id) do
    ids = String.split(id, ":")

    if length(ids) == 2 and Enum.all?(ids, &match?({:ok, _uuid}, Ecto.UUID.cast(&1))),
      do: {:ok, hd(ids), List.last(ids)},
      else: :error
  end

  @impl AlterneraWeb.Workbench.Item
  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    with {:ok, pipeline_id, exchange_id} <- parse_id(id),
         :granted <- PipelineWriteAccess.check(user, tenant_id),
         {:ok, exchange} <- FlowCompareItem.load_exchange(exchange_id, user, tenant_id),
         true <-
           FlowCompareItem.offered?(exchange) ||
             {:error, "exchange #{exchange_id} is not a request that came in"},
         {:ok, pipelines} <- FlowCompareItem.read_pipelines(user, tenant_id),
         {:ok, pipeline} <- pick(pipelines, pipeline_id) do
      {:ok,
       %{
         exchange_id: exchange_id,
         pipeline_id: pipeline_id,
         name: pipeline.name,
         origin: FlowBatch.origin(exchange.url),
         limit: @default_limit,
         run: :queued,
         run_no: run_no(),
         progress: nil,
         open: MapSet.new(),
         show: :all
       }}
    else
      :error -> {:error, "#{id} is not a comparison"}
      {:error, reason} -> {:error, reason}
      access -> {:error, "comparing runs a pipeline, which the user may not (#{access})"}
    end
  end

  defp pick(pipelines, id) do
    case Enum.find(pipelines, &(to_string(&1.id) == id and not Private.private?(&1))) do
      nil -> {:error, :no_pipeline}
      pipeline -> {:ok, pipeline}
    end
  end

  @impl AlterneraWeb.Workbench.Item
  def pins_frame?, do: true

  @impl AlterneraWeb.Workbench.Item
  def title(%{name: name}), do: "Compare many · #{name}"

  @impl AlterneraWeb.Workbench.Item
  # Called by the Workbench with a plain map, so it cannot `assign/3`.
  def actions(assigns) do
    ~H"""
    <button
      type="button"
      id={Workbench.pane_id("workbench-flow-batch-run", @pane)}
      phx-click="run"
      phx-target={@target}
      disabled={@state.run in [:queued, :running]}
      class="alternera-btn alternera-btn-primary w-full sm:w-auto"
    >
      <.icon name="hero-arrow-path" class="w-4 h-4 mr-1.5" /> Run again
    </button>
    """
  end

  @impl AlterneraWeb.Workbench.Item
  def handle_info({:flow_batch_state, key, state}, %{key: key}, _ctx), do: {:ok, state, []}

  def handle_info({:flow_batch_progress, key, no, progress}, %{key: key, state: state}, _ctx)
      when no == state.run_no,
      do: {:ok, %{state | progress: progress}, []}

  def handle_info({:flow_batch_done, key, no, outcome}, %{key: key, state: state}, _ctx)
      when no == state.run_no do
    with {:error, reason} <- outcome,
         do: Logger.info("[#{@log}] #{key} was not compared: #{inspect(reason)}")

    {:ok, %{state | run: outcome, progress: nil, open: MapSet.new(), show: :all}, []}
  end

  def handle_info(_message, _tab, _ctx), do: :unhandled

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
     |> assign(:dom_prefix, Workbench.dom_prefix(assigns[:pane] || 0))
     |> assign_new(:started, fn -> nil end)
     |> start_run()}
  end

  # `started` keeps a redraw with the state from before the start from starting
  # the run once more.
  defp start_run(
         %{assigns: %{state: %{run: :queued, run_no: no} = state, started: started}} = socket
       )
       when no != started do
    %{current_user: user, tenant_id: tenant_id, key: key} = socket.assigns
    workbench = self()
    send_item = &send(workbench, {:workbench_item, key, &1})

    tell = fn done, total ->
      # Nobody is left to tell once the page is closed.
      if not Process.alive?(workbench), do: exit(:normal)

      # A line that moves, not a message for each request.
      if done == total or rem(done, 5) == 0,
        do: send_item.({:flow_batch_progress, key, no, {done, total}})
    end

    # Before the task is there, or its result could come before this and be lost.
    socket = socket |> assign(:started, no) |> put_state(%{state | run: :running})

    start_task(fn -> run(state, user, tenant_id, tell) end, fn outcome ->
      send_item.({:flow_batch_done, key, no, outcome})
    end)

    socket
  end

  defp start_run(socket), do: socket

  # `work` in a task of its own, so that `done` hears of it however it ends.
  defp start_task(work, done) do
    {:ok, _pid} =
      Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
        task = Task.Supervisor.async_nolink(Alternera.TaskSupervisor, work)

        case Task.yield(task, :infinity) do
          {:ok, outcome} ->
            done.(outcome)

          {:exit, reason} ->
            if reason != :normal, do: Logger.error("[#{@log}] a run stopped: #{inspect(reason)}")
            done.({:error, :crashed})
        end
      end)
  end

  defp run(state, user, tenant_id, tell) do
    # Asked again: the tab may have been open since before a role changed.
    with :granted <- PipelineWriteAccess.check(user, tenant_id),
         {:ok, exchange} <- FlowCompareItem.load_exchange(state.exchange_id, user, tenant_id),
         {:ok, pipelines} <- FlowCompareItem.read_pipelines(user, tenant_id),
         {:ok, pipeline} <- pick(pipelines, state.pipeline_id),
         {:ok, tenant} <- Ash.get(Tenant, tenant_id, actor: user),
         {:ok, picked} <- FlowBatch.requests(exchange, pipeline, actor: user, limit: state.limit) do
      stored = Enum.map(pipelines, &PipelineTests.stored_form/1)
      scope = MaskingAccess.scope(user, tenant_id)
      total = length(picked.ids)
      tell.(0, total)

      summary =
        picked.ids
        |> FlowBatch.run(PipelineTests.stored_form(pipeline), stored,
          actor: user,
          tenant: tenant_id,
          describe: &request(&1, tenant_id, scope),
          summarise: &FlowComparison.findings(&1, stored, tenant_id, scope),
          progress: &tell.(&1, total),
          run: [tenant: tenant]
        )
        |> FlowBatch.add_up()

      {:ok, Map.merge(summary, Map.take(picked, [:scanned, :more?]))}
    else
      {:error, reason} -> {:error, reason}
      access -> {:error, {:access, access}}
    end
  end

  defp request(exchange, tenant_id, scope) do
    url = DataMasker.shown_url(exchange.url, tenant_id, scope)

    %{
      method: exchange.method |> to_string() |> String.upcase(),
      path: String.replace_prefix(url, FlowBatch.origin(url) || "", ""),
      requested_at: exchange.requested_at
    }
  end

  defp put_state(socket, state) do
    %{key: key} = socket.assigns
    send(self(), {:workbench_item, key, {:flow_batch_state, key, state}})
    assign(socket, :state, state)
  end

  @impl Phoenix.LiveComponent
  def handle_event("run", _params, socket),
    do: {:noreply, run_again(socket, socket.assigns.state)}

  def handle_event("limit", %{"limit" => limit}, socket) do
    case Enum.find(@limits, &(to_string(&1) == limit)) do
      nil -> {:noreply, socket}
      limit -> {:noreply, run_again(socket, %{socket.assigns.state | limit: limit})}
    end
  end

  def handle_event("toggle", %{"key" => key}, socket) do
    %{state: %{open: open} = state} = socket.assigns
    open = if key in open, do: MapSet.delete(open, key), else: MapSet.put(open, key)
    {:noreply, put_state(socket, %{state | open: open})}
  end

  def handle_event("show", %{"show" => show}, socket) do
    case Enum.find(Keyword.keys(@shows), &(to_string(&1) == show)) do
      nil -> {:noreply, socket}
      show -> {:noreply, put_state(socket, %{socket.assigns.state | show: show})}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("[#{@log}] Ignoring #{inspect(event)} (#{inspect(params)})")
    {:noreply, socket}
  end

  defp run_again(socket, state) do
    if running?(state),
      do: socket,
      else:
        socket
        |> assign(:state, %{state | run: :queued, run_no: run_no(), progress: nil})
        |> start_run()
  end

  # Not a count: a tab closed and opened again has the same key.
  defp run_no, do: System.unique_integer([:positive])

  defp running?(%{run: run}), do: run in [:queued, :running]

  # ---- Drawing -------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(assigns, id: assigns.dom_prefix <> "flow-batch", limits: @limits)

    ~H"""
    <%!-- data-place-private: recorded traffic (assets/js/assistant_place.js). --%>
    <div
      id={Workbench.item_dom_id(@key)}
      data-workbench-item={@key}
      data-flow-compare-fill
      data-place-private
    >
      <div id={@id} class="space-y-4 text-sm text-gray-900 dark:text-gray-100">
        <div class="space-y-1">
          <h2 class="text-base font-semibold">
            {@state.name}
            <.help_link topic={:flow_comparison_many} />
          </h2>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            Recorded requests to <span class="font-mono">{@state.origin}</span>
            that match the pipeline run through it as it is saved. The backends' answers come from
            the recording, so nothing is sent to them.
          </p>
        </div>

        <form id={"#{@id}-pick"} phx-change="limit" phx-target={@myself}>
          <label for={"#{@id}-limit"} class="mb-1 block text-xs font-medium">Requests</label>
          <select
            id={"#{@id}-limit"}
            name="limit"
            class="alternera-input-sm w-48"
            disabled={running?(@state)}
          >
            <option :for={limit <- @limits} value={limit} selected={limit == @state.limit}>
              The newest {limit}
            </option>
          </select>
        </form>

        <p :if={running?(@state)} id={"#{@id}-running"} role="status">
          {running(@state.progress)}
        </p>
        <FlowCompareItem.refused
          :if={match?({:error, _}, @state.run)}
          id={@id}
          reason={elem(@state.run, 1)}
        />
        <.outcome
          :if={match?({:ok, _}, @state.run)}
          id={@id}
          summary={elem(@state.run, 1)}
          state={@state}
          timezone={@timezone}
          target={@myself}
        />
      </div>
    </div>
    """
  end

  defp running(nil), do: "Looking for requests that match the pipeline…"
  defp running({done, total}), do: "Compared #{done} of #{total} requests…"

  attr :id, :string, required: true
  attr :summary, :map, required: true
  attr :state, :map, required: true
  attr :timezone, :string, required: true
  attr :target, :any, required: true

  defp outcome(%{summary: %{total: 0}} = assigns) do
    ~H"""
    <.callout kind={:info} id={"#{@id}-none"}>
      <:title>No requests to compare</:title>
      None of the {@summary.scanned} newest recorded requests to this host match the pipeline's conditions.
    </.callout>
    """
  end

  defp outcome(assigns) do
    assigns =
      assign(assigns, :requests, Map.new(assigns.summary.requests, &{&1.id, &1}))

    ~H"""
    <div id={"#{@id}-summary"} class="flex flex-wrap items-center gap-2">
      <span class="font-medium">{requests(@summary.total)}</span>
      <FlowCompareItem.pill
        :for={
          {outcome, word} <- [same: "the same", different: "different", not_compared: "not compared"]
        }
        :if={@summary.counts[outcome]}
        outcome={outcome}
      >
        {@summary.counts[outcome]} {word}
      </FlowCompareItem.pill>
      <FlowCompareItem.pill :if={@summary.ignored > 0} outcome={:ignored}>
        {if @summary.ignored == 1, do: "1 difference", else: "#{@summary.ignored} differences"} ignored by your rules
      </FlowCompareItem.pill>
    </div>
    <p :if={@summary.more?} id={"#{@id}-more"} class="text-xs text-gray-500 dark:text-gray-300">
      The {@summary.scanned} newest requests to this host were looked at. Older ones may match too.
    </p>

    <section id={"#{@id}-findings"} class="alternera-card overflow-x-auto">
      <h3 class="px-4 py-3 font-medium">What differs, the most common first</h3>
      <p :if={@summary.findings == []} class="px-4 pb-4 text-gray-500 dark:text-gray-300">
        No differences were found.
      </p>
      <table :if={@summary.findings != []} class="alternera-table alternera-table-compact text-xs">
        <thead>
          <tr>
            <th class="w-10"><span class="sr-only">Open</span></th>
            <th>Where</th>
            <th>What</th>
            <th>Old platform, example</th>
            <th>New pipeline, example</th>
            <th class="text-right">Requests</th>
          </tr>
        </thead>
        <tbody>
          <%= for {finding, index} <- Enum.with_index(@summary.findings) do %>
            <tr id={"#{@id}-finding-#{index}"} data-outcome={finding.outcome}>
              <td>
                <button
                  type="button"
                  class="alternera-icon-btn"
                  phx-click="toggle"
                  phx-value-key={finding.key}
                  phx-target={@target}
                  aria-expanded={to_string(finding.key in @state.open)}
                  aria-label={"Requests with this: #{finding.part} #{finding.name}"}
                >
                  <.disclosure_chevron open={finding.key in @state.open} size={:sm} />
                </button>
              </td>
              <td class="!whitespace-normal break-words">
                <.where finding={finding} state={@state} />
              </td>
              <td class="!whitespace-normal">
                <span :if={finding.where != :step}>{finding.part}</span>
                <span :if={finding.name} class="break-all font-mono">{finding.name}</span>
                <FlowCompareItem.pill :if={finding.outcome == :not_compared} outcome={:not_compared}>
                  Not compared
                </FlowCompareItem.pill>
                <span
                  :if={finding.note}
                  class={[
                    "block break-words",
                    finding.where != :step && "text-gray-500 dark:text-gray-300"
                  ]}
                >
                  {finding.note}
                </span>
              </td>
              <%= if finding.diff do %>
                <td colspan="2">
                  <pre
                    class="max-h-40 overflow-auto whitespace-pre-wrap break-all font-mono"
                    phx-no-format
                  >{finding.diff}</pre>
                </td>
              <% else %>
                <td class="!whitespace-normal break-all font-mono">{finding.old || "–"}</td>
                <td class="!whitespace-normal break-all font-mono">{finding.new || "–"}</td>
              <% end %>
              <td class="text-right tabular-nums">{finding.count} of {@summary.total}</td>
            </tr>
            <tr :if={finding.key in @state.open} id={"#{@id}-finding-#{index}-requests"}>
              <td></td>
              <td colspan="5" class="!whitespace-normal">
                <ul class="space-y-1 py-1">
                  <li :for={id <- Enum.take(finding.ids, 20)}>
                    <.request_link request={@requests[id]} state={@state} timezone={@timezone} />
                  </li>
                </ul>
                <p :if={finding.count > 20} class="pb-1 text-gray-500 dark:text-gray-300">
                  And {finding.count - 20} more.
                </p>
              </td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </section>

    <.request_list
      id={@id}
      summary={@summary}
      state={@state}
      timezone={@timezone}
      target={@target}
    />
    """
  end

  attr :finding, :map, required: true
  attr :state, :map, required: true

  defp where(%{finding: %{where: :step}} = assigns) do
    ~H"""
    Step
    <a
      href={~p"/pipelines"}
      data-workbench-open={
        FlowComponents.workbench_key(@finding.step.pipeline_id, hd(@finding.ids),
          step: @finding.step.step_id
        )
      }
      class="text-blue-600 hover:underline dark:text-blue-300"
    >{@finding.step.name}</a> failed
    """
  end

  defp where(%{finding: %{where: :answer}} = assigns), do: ~H"Answer to the client"
  defp where(%{finding: %{where: :order}} = assigns), do: ~H"Backend calls"

  defp where(assigns) do
    ~H"""
    <span class="break-all font-mono">{@finding.where}</span>
    """
  end

  attr :id, :string, required: true
  attr :summary, :map, required: true
  attr :state, :map, required: true
  attr :timezone, :string, required: true
  attr :target, :any, required: true

  defp request_list(assigns) do
    %{summary: summary, state: %{show: show}} = assigns
    shown = Enum.filter(summary.requests, &(show in [:all, &1.outcome]))

    assigns =
      assign(assigns,
        shown: Enum.take(shown, @listed),
        left: max(length(shown) - @listed, 0),
        shows: @shows
      )

    ~H"""
    <section id={"#{@id}-requests"} class="alternera-card overflow-x-auto">
      <div class="flex flex-wrap items-center justify-between gap-2 px-4 py-3">
        <h3 class="font-medium">Requests, the newest first</h3>
        <div class="alternera-segmented" role="group" aria-label="Show requests">
          <button
            :for={{show, label} <- @shows}
            type="button"
            id={"#{@id}-show-#{show}"}
            class="alternera-segment px-3"
            aria-pressed={to_string(@state.show == show)}
            phx-click="show"
            phx-value-show={show}
            phx-target={@target}
          >
            {label}
          </button>
        </div>
      </div>
      <p :if={@shown == []} class="px-4 pb-4 text-gray-500 dark:text-gray-300">None.</p>
      <table :if={@shown != []} class="alternera-table alternera-table-compact text-xs">
        <thead>
          <tr>
            <th>Request</th>
            <th>Result</th>
          </tr>
        </thead>
        <tbody>
          <tr
            :for={request <- @shown}
            id={"#{@id}-request-#{request.id}"}
            data-outcome={request.outcome}
          >
            <td class="!whitespace-normal">
              <.request_link request={request} state={@state} timezone={@timezone} />
            </td>
            <td class="!whitespace-normal">
              <FlowCompareItem.pill outcome={request.outcome}>{result(request)}</FlowCompareItem.pill>
              <span :if={request.reason} class="mt-1 block text-gray-500 dark:text-gray-300">
                {FlowCompareItem.refusal(request.reason)}
              </span>
            </td>
          </tr>
        </tbody>
      </table>
      <p :if={@left > 0} class="px-4 py-3 text-xs text-gray-500 dark:text-gray-300">
        And {@left} more.
      </p>
    </section>
    """
  end

  attr :request, :map, required: true
  attr :state, :map, required: true
  attr :timezone, :string, required: true

  # The request in its own tab, compared with this pipeline.
  defp request_link(%{request: %{request: nil}} = assigns), do: ~H"No longer stored"

  defp request_link(assigns) do
    ~H"""
    <a
      href={~p"/monitor?monitor_tab=http"}
      data-workbench-open={FlowCompareItem.workbench_key(@request.id, @state.pipeline_id)}
      class="break-all font-mono text-blue-600 hover:underline dark:text-blue-300"
    >{@request.request.method} {@request.request.path}</a>
    <span class="whitespace-nowrap text-gray-500 dark:text-gray-300">
      {FormatHelpers.format_timestamp(@request.request.requested_at, @timezone)}
    </span>
    """
  end

  defp result(%{outcome: :same}), do: "Same"
  defp result(%{outcome: :not_compared}), do: "Not compared"
  defp result(%{keys: [_one]}), do: "1 difference"
  defp result(%{keys: keys}), do: "#{length(keys)} differences"

  defp requests(1), do: "1 request compared:"
  defp requests(count), do: "#{count} requests:"
end
