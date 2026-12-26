defmodule AlterneraWeb.Workbench.FlowCompareItem do
  @moduledoc """
  A recorded request run through a pipeline and compared with what was
  recorded, as a Workbench item (`AlterneraWeb.Workbench.Item`), keyed
  `"flow-compare:<exchange id>"`: one tab per request, whichever pipeline it is
  compared with. `:<pipeline id>` after it names the pipeline, which is how a
  reload keeps the one picked. An exchange's Actions menu opens it.

  The pipelines whose conditions match the request are listed first, the rest
  in a group of their own; when one matches, it is picked. The request runs
  through the picked pipeline as it is saved (`Alternera.Testing.FlowRun`), its
  backend calls answered from the recording, so nothing is sent. The answer to
  the client and the backend calls are listed with what differs; a call opens
  to its differences and the two request bodies. Run again reads the pipeline
  again, for a step changed in another tab.

  The run is a task of the component (`start_async/3`), which a tab that is
  not drawn does not have: the state says `:running`, and drawing the tab
  again starts it. The state keeps the rows (`Workbench.FlowComparison`,
  masked for the viewer), not the exchanges.

  For those who may write pipelines.
  """

  use AlterneraWeb, :live_component

  @behaviour AlterneraWeb.Workbench.Item

  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.DataMasker
  alias Alternera.MaskingAccess
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Preview
  alias Alternera.Pipelines.Private
  alias Alternera.Proxy.CorrelationHeader
  alias Alternera.Proxy.RecordedBody
  alias Alternera.Testing.FlowRun
  alias Alternera.Testing.PipelineTests
  alias AlterneraWeb.ObservatoryLive.StatusColours
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.FlowBatchItem
  alias AlterneraWeb.Workbench.FlowComparison

  @log "Workbench.FlowCompareItem"

  @doc "The tab's key for exchange `exchange_id`, on `pipeline_id` when one is picked."
  @spec workbench_key(String.t(), String.t() | nil) :: String.t()
  def workbench_key(exchange_id, pipeline_id \\ nil)
  def workbench_key(exchange_id, nil), do: "flow-compare:#{exchange_id}"
  def workbench_key(exchange_id, pipeline_id), do: "flow-compare:#{exchange_id}:#{pipeline_id}"

  # ---- Item ----------------------------------------------------------------

  @impl AlterneraWeb.Workbench.Item
  def type, do: "flow-compare"

  @impl AlterneraWeb.Workbench.Item
  def valid_id?(id), do: match?({:ok, _exchange, _pipeline}, parse_id(id))

  defp parse_id(id) do
    ids = String.split(id, ":")

    if length(ids) in [1, 2] and Enum.all?(ids, &match?({:ok, _uuid}, Ecto.UUID.cast(&1))),
      do: {:ok, hd(ids), Enum.at(ids, 1)},
      else: :error
  end

  @impl AlterneraWeb.Workbench.Item
  def load(id, %{current_user: user, tenant_id: tenant_id}) do
    with {:ok, exchange_id, pipeline_id} <- parse_id(id),
         :granted <- PipelineWriteAccess.check(user, tenant_id),
         {:ok, exchange} <- load_exchange(exchange_id, user, tenant_id),
         true <-
           offered?(exchange) || {:error, "exchange #{exchange_id} is not a request that came in"},
         {:ok, pipelines} <- read_pipelines(user, tenant_id) do
      groups = groups(exchange, pipelines)
      pipeline_id = pipeline_id || only(groups.matching)

      {:ok,
       Map.merge(groups, %{
         exchange_id: exchange_id,
         request: request(exchange, user, tenant_id),
         pipeline_id: pipeline_id,
         run: if(pipeline_id, do: :running),
         open: MapSet.new()
       })}
    else
      :error -> {:error, "#{id} is not a comparison"}
      {:error, reason} -> {:error, reason}
      access -> {:error, "comparing runs a pipeline, which the user may not (#{access})"}
    end
  end

  defp only([{_name, id}]), do: id
  defp only(_none_or_several), do: nil

  # What the select offers.
  defp groups(exchange, pipelines) do
    {matching, others} =
      FlowRun.split_matching(exchange, Enum.reject(pipelines, &Private.private?/1))

    %{matching: options(matching), others: options(others)}
  end

  defp options(pipelines), do: Enum.map(pipelines, &{&1.name, to_string(&1.id)})

  @doc "Reads exchange `exchange_id` as `user`; the error says why, for the log."
  @spec load_exchange(String.t(), term(), String.t()) :: {:ok, struct()} | {:error, String.t()}
  def load_exchange(exchange_id, user, tenant_id) do
    case Preview.load_exchange(exchange_id, user, tenant_id) do
      {:ok, exchange} -> {:ok, exchange}
      :gone -> {:error, "exchange #{exchange_id} is no longer stored"}
      :error -> {:error, "exchange #{exchange_id} could not be read"}
    end
  end

  @doc "The tenant's pipelines as `user` may read them, by name."
  @spec read_pipelines(term(), String.t()) :: {:ok, [Pipeline.t()]} | {:error, String.t()}
  def read_pipelines(user, tenant_id) do
    case Ash.read(Pipeline, actor: user, tenant: tenant_id) do
      {:ok, pipelines} -> {:ok, Enum.sort_by(pipelines, &String.downcase(&1.name || ""))}
      {:error, error} -> {:error, "pipelines not readable in #{tenant_id} (#{inspect(error)})"}
    end
  end

  # The head line's facts: a URL without its query says what is compared.
  defp request(exchange, user, tenant_id) do
    scope = MaskingAccess.scope(user, tenant_id)

    %{
      method: exchange.method |> to_string() |> String.upcase(),
      url: DataMasker.shown_url(exchange.url, tenant_id, scope),
      path: URI.parse(exchange.url || "").path || "/",
      correlation_id: correlation_id(exchange, tenant_id, scope),
      requested_at: exchange.requested_at,
      time_us: exchange.response_time_us
    }
  end

  # Masked with the header it came from.
  defp correlation_id(exchange, tenant_id, scope) do
    headers = exchange.request_headers || %{}
    masked = DataMasker.shown_headers(headers, tenant_id, scope)
    CorrelationHeader.mask(exchange.correlation_id, headers, masked)
  end

  @impl AlterneraWeb.Workbench.Item
  def key(%{exchange_id: exchange_id}), do: workbench_key(exchange_id)

  @impl AlterneraWeb.Workbench.Item
  def storage_key(state), do: workbench_key(state.exchange_id, state.pipeline_id)

  @impl AlterneraWeb.Workbench.Item
  def open_key(id, tabs) do
    with {:ok, exchange_id, _pipeline_id} <- parse_id(id),
         key = workbench_key(exchange_id),
         true <- Enum.any?(tabs, &(&1.key == key)) do
      key
    else
      _not_open -> nil
    end
  end

  # Asked again with another pipeline: the open tab compares with that one.
  @impl AlterneraWeb.Workbench.Item
  def reopen(id, %{state: state}) do
    case parse_id(id) do
      {:ok, _exchange_id, pipeline_id}
      when is_binary(pipeline_id) and pipeline_id != state.pipeline_id ->
        %{state | pipeline_id: pipeline_id, run: :running}

      _same ->
        state
    end
  end

  # The panel sits at the top and takes the height it may (`data-flow-compare-fill`,
  # app.css): a comparison grows as its calls are opened.
  @impl AlterneraWeb.Workbench.Item
  def pins_frame?, do: true

  @impl AlterneraWeb.Workbench.Item
  def title(%{request: request}), do: "Compare · #{request.method} #{request.path}"

  @impl AlterneraWeb.Workbench.Item
  # Called by the Workbench with a plain map, so it cannot `assign/3`.
  def actions(assigns) do
    ~H"""
    <a
      :if={@state.pipeline_id}
      id={Workbench.pane_id("workbench-flow-compare-many", @pane)}
      href={~p"/monitor?monitor_tab=http"}
      data-workbench-open={FlowBatchItem.workbench_key(@state.pipeline_id, @state.exchange_id)}
      class="alternera-btn alternera-btn-secondary w-full sm:w-auto"
    >
      <.icon name="hero-queue-list" class="w-4 h-4 mr-1.5" /> Compare more requests
    </a>
    <button
      :if={@state.pipeline_id}
      type="button"
      id={Workbench.pane_id("workbench-flow-compare-run", @pane)}
      phx-click="run"
      phx-target={@target}
      disabled={@state.run == :running}
      class="alternera-btn alternera-btn-primary w-full sm:w-auto"
    >
      <.icon name="hero-arrow-path" class="w-4 h-4 mr-1.5" /> Run again
    </button>
    """
  end

  # The pipeline picked is in the storage key, so a reload runs it again.
  @impl AlterneraWeb.Workbench.Item
  def handle_info({:flow_compare_picked, key, state}, %{key: key}, _ctx),
    do: {:ok, state, [:persist]}

  def handle_info({:flow_compare_state, key, state}, %{key: key}, _ctx), do: {:ok, state, []}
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
     |> assign_new(:running, fn -> nil end)
     |> start_run()}
  end

  # One run at a time, for the pipeline the state names.
  defp start_run(%{assigns: %{state: %{run: :running} = state, running: nil}} = socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    %{exchange_id: exchange_id, pipeline_id: pipeline_id} = state

    socket
    |> assign(:running, pipeline_id)
    |> start_async(:run, fn -> run(exchange_id, pipeline_id, user, tenant_id) end)
  end

  defp start_run(socket), do: socket

  defp run(exchange_id, pipeline_id, user, tenant_id) do
    # Asked again: the tab may have been open since before a role changed.
    with :granted <- PipelineWriteAccess.check(user, tenant_id),
         {:ok, exchange} <- load_exchange(exchange_id, user, tenant_id),
         {:ok, pipelines} <- read_pipelines(user, tenant_id) do
      # Read again with each run: a condition may have been changed since.
      {groups(exchange, pipelines), compare(exchange, pipelines, pipeline_id, user, tenant_id)}
    else
      {:error, reason} -> {%{}, {:error, reason}}
      access -> {%{}, {:error, {:access, access}}}
    end
  end

  defp compare(exchange, pipelines, pipeline_id, user, tenant_id) do
    with {:ok, pipeline} <- pick(pipelines, pipeline_id),
         {:ok, tenant} <- Ash.get(Tenant, tenant_id, actor: user),
         stored = Enum.map(pipelines, &PipelineTests.stored_form/1),
         {:ok, run} <-
           FlowRun.run(exchange, PipelineTests.stored_form(pipeline), stored, tenant: tenant) do
      {:ok, FlowComparison.view(run, stored, tenant_id, MaskingAccess.scope(user, tenant_id))}
    end
  end

  defp pick(pipelines, id) do
    case Enum.find(pipelines, &(to_string(&1.id) == id)) do
      nil -> {:error, :no_pipeline}
      pipeline -> {:ok, pipeline}
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(:run, result, socket) do
    %{state: state, running: ran} = socket.assigns
    socket = assign(socket, :running, nil)

    cond do
      # Another pipeline was picked while this one ran.
      ran != state.pipeline_id -> {:noreply, start_run(socket)}
      match?({:ok, _outcome}, result) -> {:noreply, ran(socket, elem(result, 1))}
      true -> {:noreply, put_run(socket, {:error, crashed(result, socket)})}
    end
  end

  defp ran(socket, {groups, outcome}),
    do: socket |> assign(:state, Map.merge(socket.assigns.state, groups)) |> put_run(outcome)

  defp crashed({:exit, reason}, socket) do
    Logger.error("[#{@log}] the run of #{socket.assigns.key} stopped: #{inspect(reason)}")
    :crashed
  end

  defp put_run(socket, {:error, reason} = failed) do
    Logger.info("[#{@log}] #{socket.assigns.key} was not compared: #{inspect(reason)}")
    put_state(socket, %{socket.assigns.state | run: failed})
  end

  # The calls that differ start open: they are what the screen is for.
  defp put_run(socket, {:ok, view}) do
    open = for %{outcome: :different, index: index} <- view.calls, into: MapSet.new(), do: index
    put_state(socket, %{socket.assigns.state | run: {:ok, view}, open: open})
  end

  defp put_state(socket, state) do
    %{key: key} = socket.assigns
    send(self(), {:workbench_item, key, {:flow_compare_state, key, state}})
    assign(socket, :state, state)
  end

  @impl Phoenix.LiveComponent
  def handle_event("pick", %{"pipeline_id" => id}, socket) do
    %{state: state, key: key} = socket.assigns

    if List.keymember?(state.matching ++ state.others, id, 1) do
      state = %{state | pipeline_id: id, run: :running}
      send(self(), {:workbench_item, key, {:flow_compare_picked, key, state}})
      # Set here too, or a run that ends before the message is handled would
      # put the pipeline before this one back.
      {:noreply, socket |> assign(:state, state) |> start_run()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("run", _params, %{assigns: %{state: %{pipeline_id: id} = state}} = socket)
      when is_binary(id),
      do: {:noreply, socket |> put_state(%{state | run: :running}) |> start_run()}

  def handle_event("toggle", %{"index" => index}, socket) do
    %{state: %{open: open} = state} = socket.assigns

    case Integer.parse(index) do
      {index, ""} ->
        open =
          if index in open, do: MapSet.delete(open, index), else: MapSet.put(open, index)

        {:noreply, put_state(socket, %{state | open: open})}

      _not_an_index ->
        {:noreply, socket}
    end
  end

  def handle_event(event, params, socket) do
    Logger.warning("[#{@log}] Ignoring #{inspect(event)} (#{inspect(params)})")
    {:noreply, socket}
  end

  # ---- Drawing -------------------------------------------------------------

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns = assign(assigns, :id, assigns.dom_prefix <> "flow-compare")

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
          <h2 class="break-all font-mono text-base font-semibold">
            {@state.request.method} {@state.request.url}
            <.help_link topic={:flow_comparison} />
          </h2>
          <p class="text-xs text-gray-500 dark:text-gray-300">
            Recorded {FormatHelpers.format_timestamp(@state.request.requested_at, @timezone)}<span :if={
              @state.request.correlation_id
            }> · correlation id <span class="font-mono">{@state.request.correlation_id}</span></span>
          </p>
        </div>

        <form id={"#{@id}-pick"} phx-change="pick" phx-target={@myself} class="max-w-xl">
          <label for={"#{@id}-pipeline"} class="mb-1 block text-xs font-medium">
            New pipeline
          </label>
          <select id={"#{@id}-pipeline"} name="pipeline_id" class="alternera-input-sm w-full">
            <option :if={is_nil(@state.pipeline_id)} value="">Choose a pipeline…</option>
            <optgroup
              :for={
                {label, pipelines} <- [
                  {"Matches this request", @state.matching},
                  {"Does not match this request", @state.others}
                ]
              }
              :if={pipelines != []}
              label={label}
            >
              <option :for={{name, id} <- pipelines} value={id} selected={id == @state.pipeline_id}>
                {name}
              </option>
            </optgroup>
          </select>
          <p :if={@state.matching == []} id={"#{@id}-no-match"} class="mt-1 text-xs">
            No pipeline has conditions that match this request.
          </p>
          <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
            The recorded request runs through the pipeline as it is saved. The backends' answers
            come from the recording, so nothing is sent to them.
          </p>
        </form>

        <p :if={@state.run == :running} id={"#{@id}-running"} role="status">
          Running the request through the pipeline…
        </p>
        <.refused :if={match?({:error, _}, @state.run)} id={@id} reason={elem(@state.run, 1)} />
        <.comparison
          :if={match?({:ok, _}, @state.run)}
          id={@id}
          view={elem(@state.run, 1)}
          state={@state}
          target={@myself}
        />
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :reason, :any, required: true

  @doc "Why nothing was compared, as a notice."
  def refused(assigns) do
    assigns = assign(assigns, :text, refusal(assigns.reason))

    ~H"""
    <.callout kind={:warning} id={"#{@id}-refused"}>
      <:title>Not compared</:title>
      {@text}
    </.callout>
    """
  end

  @doc "Why a request was not compared, in words (`FlowRun.run/4`'s reasons and this item's own)."
  @spec refusal(term()) :: String.t()
  def refusal(:ambiguous),
    do:
      "More than one recorded request has this correlation id, so the backend calls cannot be " <>
        "told apart."

  def refusal(:incomplete),
    do: "Backend calls may still arrive for this request. Run again in half a minute."

  def refusal({:request_body, reason}),
    do: "The request body #{RecordedBody.describe(reason)}, so the request cannot be run again."

  def refusal({:not_matched, detail}),
    do: "The pipeline's conditions do not match this request: #{condition(detail[:condition])}."

  def refusal({:failed, %{reason: :timeout}}), do: "The run took too long and was stopped."
  def refusal({:failed, %{message: message}}), do: "The run stopped: #{message}"

  def refusal({:access, access}),
    do: PipelineWriteAccess.refusal_message(access, "run a request through a pipeline")

  def refusal(:no_pipeline), do: "The pipeline no longer exists."
  def refusal(:not_read), do: "The request is no longer stored."
  def refusal(_logged), do: "Something went wrong while running it. The log says what."

  defp condition(%{"type" => type} = condition) do
    value = condition["pattern"] || condition["value"]
    if is_binary(value), do: "#{type} #{value}", else: type
  end

  defp condition(_unnamed), do: "none of them names why"

  attr :id, :string, required: true
  attr :view, :map, required: true
  attr :state, :map, required: true
  attr :target, :any, required: true

  defp comparison(assigns) do
    ~H"""
    <div id={"#{@id}-summary"} data-result={@view.result} class="flex flex-wrap gap-2">
      <.pill :for={{outcome, text} <- summary(@view)} outcome={outcome}>{text}</.pill>
    </div>

    <.callout :if={@view.not_replayable != []} kind={:warning} id={"#{@id}-not-replayable"}>
      <:title>This pipeline cannot be compared this way yet</:title>
      Only HTTP calls can be answered from the recording. {steps(@view.not_replayable)} reaches outside
      in another way and was not run, so what comes after it says little.
    </.callout>

    <.callout :if={@view.failures != []} kind={:error} id={"#{@id}-failures"}>
      <:title>
        {if length(@view.failures) == 1,
          do: "A step failed",
          else: "#{length(@view.failures)} steps failed"}
      </:title>
      <ul class="space-y-1">
        <li :for={failure <- @view.failures}>
          <.step_link step={failure.step} state={@state} />: {failure.message}
        </li>
      </ul>
    </.callout>

    <section id={"#{@id}-answer"} class="alternera-card overflow-x-auto">
      <h3 class="px-4 py-3 font-medium">Answer to the client</h3>
      <table class="alternera-table alternera-table-compact text-xs">
        <thead>
          <tr>
            <th class="w-1/4">Part</th>
            <th>Old platform, recorded</th>
            <th>New pipeline</th>
            <th class="w-1/4">Result</th>
          </tr>
        </thead>
        <tbody>
          <.difference :for={row <- @view.answer} row={row} />
        </tbody>
      </table>
    </section>

    <section id={"#{@id}-calls"} class="alternera-card overflow-x-auto">
      <h3 class="px-4 py-3 font-medium">Backend calls, in the old platform's order</h3>
      <p :if={@view.calls == []} class="px-4 pb-4 text-gray-500 dark:text-gray-300">
        Neither side called a backend.
      </p>
      <table :if={@view.calls != []} class="alternera-table alternera-table-compact text-xs">
        <thead>
          <tr>
            <th class="w-10"><span class="sr-only">Open</span></th>
            <th>Call</th>
            <th>Old platform</th>
            <th>New pipeline</th>
            <th>Result</th>
          </tr>
        </thead>
        <tbody>
          <%= for call <- @view.calls do %>
            <tr id={"#{@id}-call-#{call.index}"} data-outcome={call.outcome}>
              <td>
                <button
                  type="button"
                  class="alternera-icon-btn"
                  phx-click="toggle"
                  phx-value-index={call.index}
                  phx-target={@target}
                  aria-expanded={to_string(call.index in @state.open)}
                  aria-label={"Details of #{call.method} #{call.url}"}
                >
                  <.disclosure_chevron open={call.index in @state.open} size={:sm} />
                </button>
              </td>
              <td class="break-all font-mono">{call.method} {call.url}</td>
              <td class="whitespace-nowrap">
                <%= if call.old do %>
                  {call.old.status || "no answer"} · {milliseconds(call.old.time_us)}
                <% else %>
                  <span class="text-gray-500 dark:text-gray-300">Did not make this call</span>
                <% end %>
              </td>
              <td>
                <%= if call.made_by do %>
                  <.step_link step={call.made_by} state={@state} />
                <% else %>
                  <span class="text-gray-500 dark:text-gray-300">No step made this call</span>
                <% end %>
              </td>
              <td>
                <.pill outcome={call.outcome}>{call_result(call)}</.pill>
              </td>
            </tr>
            <tr :if={call.index in @state.open} id={"#{@id}-call-#{call.index}-details"}>
              <td colspan="5" class="!whitespace-normal">
                <.call_details id={"#{@id}-call-#{call.index}"} call={call} />
              </td>
            </tr>
          <% end %>
        </tbody>
      </table>
      <div :if={@view.order} id={"#{@id}-order"} class="space-y-1 px-4 py-3 text-xs">
        <.pill outcome={:different}>Order differs</.pill>
        <p>Old platform: <span class="font-mono">{Enum.join(@view.order.old, ", ")}</span></p>
        <p>New pipeline: <span class="font-mono">{Enum.join(@view.order.new, ", ")}</span></p>
      </div>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :call, :map, required: true

  defp call_details(assigns) do
    ~H"""
    <div class="space-y-3 py-1">
      <table :if={@call.details != []} class="alternera-table alternera-table-plain text-xs">
        <thead>
          <tr>
            <th class="w-1/4">Part</th>
            <th>Old platform</th>
            <th>New pipeline</th>
            <th class="w-1/4">Result</th>
          </tr>
        </thead>
        <tbody>
          <.difference :for={row <- @call.details} row={row} />
        </tbody>
      </table>
      <div class="grid grid-cols-1 gap-3 lg:grid-cols-2">
        <.sent
          id={"#{@id}-old"}
          title="The old platform sent"
          made?={@call.old != nil}
          body={@call.old_body}
        />
        <.sent
          id={"#{@id}-new"}
          title="The new pipeline would send"
          made?={@call.made_by != nil}
          body={@call.new_body}
        />
      </div>
      <p :if={@call.made_by} class="text-gray-500 dark:text-gray-300">
        Nothing was sent to {@call.host}. <span :if={@call.outcome == :extra}>{extra(@call)}</span>
      </p>
    </div>
    """
  end

  defp extra(%{answered?: true}),
    do: "The closest recorded call answered it, one that the pipeline also makes itself."

  defp extra(%{forwarded?: true}), do: "The recording has no answer to this call."

  defp extra(_by_a_step),
    do: "The recording has no answer to this call, so the step failed."

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :made?, :boolean, required: true
  attr :body, :string, default: nil

  defp sent(assigns) do
    ~H"""
    <div class="min-w-0">
      <p class="mb-1 font-medium">{@title}</p>
      <pre
        :if={@body}
        id={@id}
        class="max-h-72 overflow-auto rounded border border-gray-200 p-2 font-mono dark:border-gray-700"
        phx-no-format
      >{@body}</pre>
      <p :if={is_nil(@body)} class="text-gray-500 dark:text-gray-300">
        {if @made?, do: "No body", else: "Nothing"}
      </p>
    </div>
    """
  end

  attr :row, :map, required: true

  defp difference(assigns) do
    ~H"""
    <tr data-outcome={@row.outcome}>
      <td class="break-all">
        {@row.part}
        <span :if={@row[:name]} class="font-mono">{@row.name}</span>
      </td>
      <%= if @row[:diff] do %>
        <td colspan="2">
          <pre class="max-h-72 overflow-auto whitespace-pre-wrap break-all font-mono" phx-no-format>{@row.diff}</pre>
        </td>
      <% else %>
        <td class="break-all font-mono">{@row.old || "–"}</td>
        <td class="break-all font-mono">{@row.new || "–"}</td>
      <% end %>
      <td class="!whitespace-normal">
        <.pill outcome={@row.outcome}>{word(@row.outcome)}</.pill>
        <span :if={@row[:note]} class="mt-1 block text-gray-500 dark:text-gray-300">
          {@row.note}
        </span>
      </td>
    </tr>
    """
  end

  attr :step, :map, required: true
  attr :state, :map, required: true

  # The pipeline's flow as a tab after this one, on the step.
  defp step_link(assigns) do
    ~H"""
    <span :if={is_nil(@step[:step_id])}>{@step.name}</span>
    <a
      :if={@step[:step_id]}
      href={~p"/pipelines"}
      data-workbench-open={
        FlowComponents.workbench_key(@step.pipeline_id, @state.exchange_id, step: @step.step_id)
      }
      class="text-blue-600 hover:underline dark:text-blue-300"
    >{@step.name}</a>
    """
  end

  attr :outcome, :atom, required: true
  slot :inner_block, required: true

  @doc "A result as a pill, in the colours of an outcome."
  def pill(assigns) do
    ~H"""
    <span class={["alternera-pill", colour(@outcome)]}>{render_slot(@inner_block)}</span>
    """
  end

  defp colour(:same), do: StatusColours.status_pill(:passed)

  defp colour(outcome) when outcome in [:ignored, :not_compared],
    do: StatusColours.status_pill(nil)

  defp colour(_differs), do: StatusColours.status_pill(:failed)

  defp word(:same), do: "Same"
  defp word(:different), do: "Differs"
  defp word(:ignored), do: "Ignored"
  defp word(:not_compared), do: "Not compared"

  defp call_result(%{outcome: :same}), do: "Same request"
  defp call_result(%{outcome: :missing}), do: "Missing"
  defp call_result(%{outcome: :extra}), do: "Extra"
  defp call_result(%{outcome: :not_compared}), do: "Not fully compared"

  defp call_result(%{parts: [:body], differs: count}), do: "Body differs: #{fields(count)}"
  defp call_result(%{differs: count}), do: "Differs: #{fields(count)}"

  defp fields(1), do: "1 field"
  defp fields(count), do: "#{count} fields"

  # The head's pills: the answer, the calls by outcome, then what was left out.
  defp summary(view) do
    answer =
      cond do
        not view.answered? ->
          {:not_compared, "No answer to compare"}

        view.answer_differs > 0 ->
          {:different, "Answer differs: #{fields(view.answer_differs)}"}

        Enum.any?(view.answer, &(&1.outcome == :not_compared)) ->
          {:not_compared, "Answer not fully compared"}

        true ->
          {:same, "Same answer"}
      end

    calls =
      for {outcome, text} <- [
            same: "the same",
            different: "different",
            missing: "missing",
            extra: "extra",
            not_compared: "not fully compared"
          ],
          count = view.counts[outcome],
          do: {outcome, "#{count} backend #{if count == 1, do: "call", else: "calls"} #{text}"}

    order = if view.order, do: [{:different, "Another order"}], else: []
    ignored = if view.ignored > 0, do: [{:ignored, "#{fields(view.ignored)} ignored"}], else: []
    [answer | calls] ++ order ++ ignored
  end

  defp steps(list), do: list |> Enum.map(&"\"#{&1.step.name}\"") |> Enum.uniq() |> Enum.join(", ")

  defp milliseconds(nil), do: "unknown time"
  defp milliseconds(us), do: "#{round(us / 1000)} ms"

  @doc "Whether the Actions menu of `exchange` offers the comparison: a request that came in."
  @spec offered?(map()) :: boolean()
  def offered?(%{direction: direction}), do: to_string(direction) == "reverse"
  def offered?(_exchange), do: false
end
