defmodule AlterneraWeb.PipelinesLive.FlowExecutionsPanel do
  @moduledoc """
  The flow's **Executions** mode drawn (`FlowExecutions` holds its state):

    * `sidebar/1`, left of the diagram: Refresh, and the time range control
      (`range_select`) over the pipeline's recorded executions in it, a page
      at a time, newest first, the connected exchange, or the one the flow
      was opened with, pinned over them when they do not hold it (badged
      Connected or Opened). A click previews one's exchange in the diagram.
    * `panel/1`, in the details column: the execution picked, Replay this
      request… and Connect pipeline to this exchange. With something selected on the diagram it
      shares the column with the selection's details, a tab each
      (`FlowComponents`, `FlowExecutions.show_panel/2`).

  A replay made from a pipeline's page carries a `replay` badge, purple, on
  its row and in the panel, which says what it replays.
  The panel's Replay this request… also stands on a connected exchange no
  longer stored, while it previews from the pipeline's copy.

  Outcomes are in words, sky for a pass and orange for a failure, as the
  Observatory's (`ObservatoryLive.StatusColours`). URLs show as their path:
  an execution's stored URL is not masked for the viewer, and the query is
  what masking would hide.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.Components.HelpLink, only: [help_link: 1]

  alias Alternera.Pipelines.Triggers.Verdict
  alias AlterneraWeb.Components.PipelineExecutionComponents
  alias AlterneraWeb.Filters.RangeSelect
  alias AlterneraWeb.PipelinesLive.FlowExecutionMode
  alias AlterneraWeb.PipelinesLive.FlowExecutions
  alias AlterneraWeb.PipelinesLive.FlowFrame
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.LastMatch

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true

  def sidebar(assigns) do
    assigns =
      assign(assigns,
        executions: assigns.flow.executions,
        window: assigns.flow.executions_window,
        timezone: FlowExecutions.timezone(assigns.current_user),
        pinned: FlowExecutions.pinned(assigns.flow),
        linked: FlowState.linked_exchange_id(assigns.flow),
        previewed: FlowExecutions.previewed(assigns.flow),
        can_replay?: FlowExecutions.replay_offered?(assigns.flow)
      )

    ~H"""
    <%!-- data-place-private: the rows name recorded requests
         (assets/js/assistant_place.js). --%>
    <aside
      id={"#{@id}-executions-list"}
      class="alternera-flow-history-list"
      aria-label="Executions"
      data-palette-section="Executions"
      data-place-private
    >
      <div class="border-b border-gray-200 px-3 py-2 dark:border-gray-700">
        <div class="flex items-start justify-between gap-2">
          <div class="min-w-0">
            <h2 class="text-sm font-semibold text-gray-900 dark:text-white">Executions</h2>
            <p class="text-xs text-gray-500 dark:text-gray-400">
              {if FlowRequestDraft.draft?(@flow),
                do:
                  "The live pipeline's. Click one to run this draft on its request: nothing is sent.",
                else: "Click one to preview its exchange."}
            </p>
          </div>
          <.refresh_button
            id={"#{@id}-executions-refresh"}
            compact
            disabled={@window.errors != %{}}
            phx-click="flow_execution_refresh"
            phx-target={@target}
          />
        </div>
        <%!-- Each field has its own change event; the form is what they
             post through. --%>
        <form
          id={"#{@id}-executions-filter"}
          class="mt-2 space-y-1"
          phx-submit="flow_noop"
          phx-target={@target}
        >
          <RangeSelect.range_select
            id={"#{@id}-executions-range"}
            name="time_range"
            range={@window.range}
            anchor={@window.anchor}
            date_from={@window.date_from}
            date_to={@window.date_to}
            timezone={@timezone}
            default={FlowExecutions.default_range()}
            compact
            step_event="flow_execution_step"
            step_target={@target}
            phx-change="flow_execution_range"
            phx-target={@target}
          />
          <%= if @window.range == :custom do %>
            <.date_field
              id={"#{@id}-executions-date-from"}
              name="date_from"
              label="From"
              value={@window.date_from}
              error={@window.errors[:date_from]}
              target={@target}
            />
            <.date_field
              id={"#{@id}-executions-date-to"}
              name="date_to"
              label="To"
              value={@window.date_to}
              error={@window.errors[:date_to]}
              target={@target}
            />
          <% end %>
        </form>
      </div>
      <p
        :if={@executions.scan_capped_from}
        id={"#{@id}-executions-scan-cap"}
        class="border-b border-gray-200 px-3 py-1.5 text-xs text-gray-500 dark:border-gray-700 dark:text-gray-400"
      >
        Limited to the most recent {@executions.scan_cap_limit} rows of the tenant's traffic, from {at_text(
          @executions.scan_capped_from,
          @current_user
        )}.
      </p>
      <p
        :if={@executions.rows == [] and is_nil(@pinned)}
        id={"#{@id}-executions-empty"}
        class="px-3 py-2 text-xs text-gray-500 dark:text-gray-400"
      >
        No executions in this time range.
      </p>
      <ol class="min-h-0 flex-1 overflow-y-auto py-1">
        <li
          :if={@pinned}
          id={"#{@id}-execution-pinned"}
          data-exchange={@pinned.exchange_id}
          aria-current={to_string(@pinned.exchange_id == @previewed)}
          class="alternera-flow-history-row"
        >
          <button
            type="button"
            id={"#{@id}-execution-pick-pinned"}
            phx-click="flow_execution_pick"
            phx-value-exchange={@pinned.exchange_id}
            phx-target={@target}
            class="min-w-0 flex-1 text-left"
          >
            <span class="flex items-center gap-1.5">
              <.alternera_badge :if={@pinned.connected?} color="sky">Connected</.alternera_badge>
              <.alternera_badge :if={not @pinned.connected?} color="gray">Opened</.alternera_badge>
            </span>
            <span class="block text-xs tabular-nums text-gray-500 dark:text-gray-400">
              {at_text(@pinned.at, @current_user)}
            </span>
          </button>
        </li>
        <li
          :for={row <- @executions.rows}
          id={"#{@id}-execution-#{row.id}"}
          data-exchange={row.exchange_id}
          aria-current={to_string(row.exchange_id != nil and row.exchange_id == @previewed)}
          class="alternera-flow-history-row"
        >
          <button
            type="button"
            id={"#{@id}-execution-pick-#{row.id}"}
            phx-click="flow_execution_pick"
            phx-value-exchange={row.exchange_id}
            phx-target={@target}
            disabled={is_nil(row.exchange_id)}
            title={if is_nil(row.exchange_id), do: "No exchange was recorded for this execution"}
            class="min-w-0 flex-1 text-left"
          >
            <span class="block text-xs tabular-nums text-gray-500 dark:text-gray-400">
              {at_text(row.at, @current_user)}
            </span>
            <span
              class="block truncate font-mono text-xs text-gray-900 dark:text-white"
              title={row.path}
            >
              {row.method} {row.path}
            </span>
            <span class="mt-0.5 flex flex-wrap items-center gap-1">
              <.outcome_badge row={row} />
              <.alternera_badge
                :if={row.exchange_id != nil and row.exchange_id == @linked}
                color="sky"
              >
                connected
              </.alternera_badge>
              <.alternera_badge :if={row.replay_of} color="purple">replay</.alternera_badge>
              <.alternera_badge :if={row.async_run} color="indigo">async run</.alternera_badge>
              <.alternera_badge :if={row.consumed} color="teal">message</.alternera_badge>
            </span>
            <span class="block text-xs tabular-nums text-gray-500 dark:text-gray-400">
              {details_text(row)}
            </span>
          </button>
          <button
            :if={replayable?(@flow, row, @can_replay?) and row.exchange_id == @previewed}
            type="button"
            id={"#{@id}-execution-replay-#{row.id}"}
            phx-click="flow_execution_replay"
            phx-value-exchange={row.exchange_id}
            phx-target={@target}
            title="Replay this request…"
            aria-label="Replay this request"
            class="alternera-icon-btn"
          >
            <.icon name="hero-paper-airplane" class="w-4 h-4" />
          </button>
        </li>
      </ol>
      <.alternera_pagination
        id={"#{@id}-executions-pager"}
        current_page={@window.page}
        has_next_page={@executions.has_next?}
        per_page={FlowExecutions.per_page()}
        page_event="flow_execution_page"
        target={@target}
      />
    </aside>
    """
  end

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true

  def panel(assigns) do
    row = FlowExecutions.shown(assigns.flow)

    assigns =
      assign(assigns,
        row: row,
        connected?: row != nil and row.exchange_id == FlowState.linked_exchange_id(assigns.flow),
        revision: Map.get(assigns.flow.pipeline, :revision),
        draft_drawn?: FlowRequestDraft.drawn?(assigns.flow),
        copy_at: copy_at(assigns.flow, row),
        can_replay?: FlowExecutions.replay_offered?(assigns.flow)
      )

    ~H"""
    <%!-- Narrower than a step's details: the executions take the left. --%>
    <aside
      id={"#{@id}-executions"}
      class="alternera-flow-details sm:w-[var(--flow-details-width,20rem)]"
      aria-label="Execution"
      data-place-private
    >
      <div class="flex items-start gap-2 border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="min-w-0 flex-1">
          <h2 class="text-base font-semibold text-gray-900 dark:text-white">Execution</h2>
          <p class="text-xs text-gray-500 dark:text-gray-400">
            What ran, and its exchange in the preview.
          </p>
        </div>
        <.help_link topic={:pipeline_flow} />
      </div>
      <div class="min-h-0 flex-1 space-y-4 overflow-y-auto px-4 py-3 text-sm">
        <p
          :if={is_nil(@row)}
          id={"#{@id}-execution-hint"}
          class="text-xs text-gray-500 dark:text-gray-400"
        >
          Pick an execution to preview its exchange. Click a step for its details.
        </p>
        <%= if @row do %>
          <section id={"#{@id}-execution-details"} class="space-y-2">
            <p class="text-xs tabular-nums text-gray-600 dark:text-gray-300">
              {at_text(@row.at, @current_user)}
            </p>
            <p
              :if={@row.path}
              class="break-all font-mono text-xs text-gray-900 dark:text-white"
            >
              {@row.method} {@row.path}
            </p>
            <div class="flex flex-wrap items-center gap-1.5">
              <.outcome_badge row={@row} />
              <.alternera_badge :if={@row.replay_of} color="purple">replay</.alternera_badge>
              <.alternera_badge :if={@row.async_run} color="indigo">async run</.alternera_badge>
              <.alternera_badge :if={@row.consumed} color="teal">message</.alternera_badge>
              <span class="text-xs tabular-nums text-gray-500 dark:text-gray-400">
                {details_text(@row)}
              </span>
            </div>
            <p
              :if={@row.replay_of}
              id={"#{@id}-execution-replay-of"}
              class="text-xs text-gray-600 dark:text-gray-300"
            >
              <%= if FlowExecutions.offered?(@flow, @row.replay_of) do %>
                <button
                  type="button"
                  phx-click="flow_execution_pick"
                  phx-value-exchange={@row.replay_of}
                  phx-target={@target}
                  class="text-blue-600 hover:underline dark:text-blue-400"
                >
                  Replay of {source_text(@row.replay_of, @current_user)}
                </button>
              <% else %>
                Replay of {source_text(@row.replay_of, @current_user)}
              <% end %>
            </p>
            <p
              :if={@row.async_run}
              id={"#{@id}-execution-async-run"}
              class="text-xs text-gray-600 dark:text-gray-300"
            >
              The run of Async step <span class="font-mono">{@row.async_run.step_id}</span>, started by
              <%= cond do %>
                <% is_nil(@row.async_run.started_by) -> %>
                  an exchange not recorded
                <% FlowExecutions.offered?(@flow, @row.async_run.started_by) -> %>
                  <button
                    type="button"
                    phx-click="flow_execution_pick"
                    phx-value-exchange={@row.async_run.started_by}
                    phx-target={@target}
                    class="text-blue-600 hover:underline dark:text-blue-400"
                  >
                    {source_text(@row.async_run.started_by, @current_user)}
                  </button>
                <% true -> %>
                  {source_text(@row.async_run.started_by, @current_user)}
              <% end %>
            </p>
            <p
              :if={@row.consumed}
              id={"#{@id}-execution-consumed"}
              class="text-xs text-gray-600 dark:text-gray-300"
            >
              The run of message <span class="break-all font-mono">{@row.consumed.message_id || "?"}</span>{delivery_text(
                @row.consumed.receive_count
              )}{if @row.status != :gone, do: ":"}
              <.alternera_badge
                :if={@row.status != :gone}
                id={"#{@id}-execution-verdict"}
                class="ml-1"
                data-verdict={consumed_verdict(@row)}
                color={PipelineExecutionComponents.verdict_colour(consumed_verdict(@row))}
              >
                {PipelineExecutionComponents.verdict_text(consumed_verdict(@row))}
              </.alternera_badge>
            </p>
            <p :if={@row.error} class="break-words text-xs text-gray-700 dark:text-gray-200">
              {@row.error}
            </p>
            <p
              :if={@row.revision && (@row.revision != @revision or @draft_drawn?)}
              id={"#{@id}-execution-revision-note"}
              class="text-xs text-gray-600 dark:text-gray-300"
            >
              It ran at revision {@row.revision}; the preview shows {if @draft_drawn?,
                do: "this draft",
                else: "revision #{@revision}"} run on its exchange.
            </p>
            <p class="flex items-center gap-1 text-xs text-gray-600 dark:text-gray-300">
              <span class="min-w-0 truncate font-mono" title={@row.exchange_id}>{@row.exchange_id}</span>
              <.copy_button
                id={"#{@id}-execution-copy-id"}
                text={@row.exchange_id}
                title="Copy the exchange id"
              />
            </p>
          </section>
          <.alternera_button
            :if={replayable?(@flow, @row, @can_replay?)}
            id={"#{@id}-execution-replay"}
            size="sm"
            variant="secondary"
            phx-click="flow_execution_replay"
            phx-value-exchange={@row.exchange_id}
            phx-target={@target}
          >
            <.icon name="hero-paper-airplane" class="w-4 h-4 mr-1" /> Replay this request…
          </.alternera_button>
          <%!-- A test of this pipeline from the execution's exchange
               (`FlowTestActions.save_execution/3`); the flow then shows
               it in Tests. `busy`: the save runs in the event. --%>
          <.alternera_button
            :if={@flow.can_write? and @row.exchange_id != nil and @row.status != :gone}
            id={"#{@id}-execution-save-test"}
            size="sm"
            variant="secondary"
            phx-click="flow_execution_save_test"
            phx-value-exchange={@row.exchange_id}
            phx-target={@target}
            title="Make a test of this pipeline from this execution's exchange"
            busy
          >
            <.icon name="hero-document-plus" class="w-4 h-4 mr-1" /> Save as test
          </.alternera_button>
          <section :if={@connected?} id={"#{@id}-execution-connected"} class="space-y-1">
            <.alternera_badge color="sky">Connected</.alternera_badge>
            <p :if={@copy_at} class="text-xs text-gray-600 dark:text-gray-300">
              From the copy of {LastMatch.absolute_time(@copy_at, @current_user)}: the exchange is no longer stored.
            </p>
          </section>
          <%= if not @connected? and @flow.can_write? do %>
            <section :if={@row.status != :gone} class="space-y-1">
              <.alternera_button
                id={"#{@id}-execution-connect"}
                size="sm"
                phx-click="flow_execution_connect"
                phx-value-exchange={@row.exchange_id}
                phx-target={@target}
              >
                Connect pipeline to this exchange
              </.alternera_button>
              <p class="text-xs text-gray-500 dark:text-gray-400">
                Keeps a copy of the exchange and its executions, so previews still work after the traffic is deleted.
              </p>
            </section>
            <p
              :if={@row.status == :gone}
              id={"#{@id}-execution-not-connectable"}
              class="text-xs text-gray-500 dark:text-gray-400"
            >
              The exchange is no longer stored, so it cannot be connected.
            </p>
          <% end %>
        <% end %>
      </div>
    </aside>
    """
  end

  @doc """
  What the diagram shows of the execution picked (`FlowExecutionMode`), in
  the bar over it: the As recorded / Preview toggle, in Preview the
  revision it runs through (Preview against), and a line naming what is
  drawn: "As recorded · rev N · <time>" or "Preview · rev M · on the
  exchange of <time>".
  """
  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true

  def mode_bar(assigns) do
    assigns =
      assign(assigns,
        heading: FlowExecutionMode.heading(assigns.flow),
        preview?: FlowExecutionMode.preview?(assigns.flow)
      )

    ~H"""
    <div :if={@heading} id={"#{@id}-execution-mode-bar"} class="flex flex-wrap items-center gap-2">
      <div
        id={"#{@id}-execution-mode"}
        class="alternera-segmented"
        role="radiogroup"
        aria-label="What the diagram shows of the execution"
      >
        <button
          type="button"
          role="radio"
          id={"#{@id}-execution-mode-recorded"}
          aria-checked={to_string(not @preview?)}
          phx-click="flow_execution_mode"
          phx-value-mode="recorded"
          phx-target={@target}
          class="alternera-segment px-3"
          title="The revision the execution ran on, with what it recorded: nothing runs"
        >
          As recorded
        </button>
        <button
          type="button"
          role="radio"
          id={"#{@id}-execution-mode-preview"}
          aria-checked={to_string(@preview?)}
          phx-click="flow_execution_mode"
          phx-value-mode="preview"
          phx-target={@target}
          class="alternera-segment px-3"
          title="Run the exchange through a revision, as Configuration previews: nothing is sent or stored"
        >
          Preview
        </button>
      </div>
      <form
        :if={@preview?}
        id={"#{@id}-execution-preview-form"}
        phx-change="flow_execution_preview"
        phx-submit="flow_noop"
        phx-target={@target}
        class="inline-flex items-center gap-1.5 text-xs text-gray-700 dark:text-gray-200"
      >
        <label for={"#{@id}-execution-preview-revision"}>Preview against</label>
        <select
          id={"#{@id}-execution-preview-revision"}
          name="revision"
          class="alternera-input-xs w-auto"
        >
          <option
            :for={{value, label} <- FlowExecutionMode.options(@flow)}
            value={value}
            selected={value == FlowExecutionMode.selected_option(@flow)}
          >
            {label}
          </option>
        </select>
      </form>
      <span id={"#{@id}-execution-mode-heading"} class="text-xs text-gray-600 dark:text-gray-300">
        <%= case @heading do %>
          <% {:recorded, revision, at} -> %>
            As recorded<span :if={revision}> · rev {revision}</span><span :if={at}> · {at_text(
              at,
              @current_user
            )}</span>
          <% {:preview, label, at} -> %>
            Preview · {label}<span :if={at}> · on the exchange of {at_text(at, @current_user)}</span>
        <% end %>
      </span>
      <FlowFrame.inputs_button id={@id} state={@flow} target={@target} />
    </div>
    """
  end

  @doc "A custom range's date, as the pipelines Executions tab's, compact."
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, required: true
  attr :error, :string, default: nil
  attr :target, :any, default: nil
  attr :event, :string, default: "flow_execution_dates"

  def date_field(assigns) do
    ~H"""
    <div>
      <input
        id={@id}
        aria-label={@label}
        title={@label}
        type="datetime-local"
        name={@name}
        value={@value}
        phx-change={@event}
        phx-target={@target}
        class={["alternera-input-xs w-full", @error && "alternera-input-error"]}
      />
      <p :if={@error} class="mt-0.5 text-xs text-red-600 dark:text-red-400">{@error}</p>
    </div>
    """
  end

  # The execution's outcome and its exchange's status, in words; a gone
  # exchange says so in place of a code.
  attr :row, :map, required: true

  defp outcome_badge(assigns) do
    ~H"""
    <.alternera_badge :if={outcome_text(@row) != ""} color={outcome_colour(@row)}>
      {outcome_text(@row)}
    </.alternera_badge>
    <.alternera_badge :if={@row.status == :gone} color="gray">no longer stored</.alternera_badge>
    """
  end

  defp outcome_colour(%{success?: false}), do: "orange"
  defp outcome_colour(%{success?: true}), do: "sky"
  defp outcome_colour(_unknown), do: "gray"

  defp outcome_text(row) do
    code = if is_integer(row.status), do: row.status

    word =
      case row.success? do
        true -> "ok"
        false -> "failed"
        nil -> nil
      end

    [code, word] |> Enum.reject(&is_nil/1) |> Enum.join(" ")
  end

  # The verdict a consumed message's recorded status gives
  # (`Verdict.kind/1`, the rule the runner settles by).
  defp consumed_verdict(row), do: Verdict.kind(if(is_integer(row.status), do: row.status))

  defp delivery_text(count) when is_integer(count), do: ", delivery #{count}"
  defp delivery_text(_count), do: ""

  defp details_text(row) do
    [row.time_us && format_us(row.time_us), row_version(row)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  defp row_version(%{draft_run?: true}), do: "Draft"
  defp row_version(%{revision: nil}), do: nil
  defp row_version(%{revision: revision}), do: "rev #{revision}"

  # A gone exchange still goes from the pipeline's copy of it.
  defp replayable?(flow, row, can_replay?) do
    can_replay? and is_binary(row.exchange_id) and
      (row.status != :gone or copy_at(flow, row) != nil)
  end

  defp source_text(exchange_id, user) do
    case FlowExecutions.exchange_time(exchange_id) do
      nil -> "an earlier exchange"
      at -> at_text(at, user)
    end
  end

  defp at_text(nil, _user), do: ""
  defp at_text(at, user), do: LastMatch.absolute_time(at, user)

  # When the copy shown was taken, once the picked exchange is gone.
  defp copy_at(%{preview: %{exchange_id: id, setup: %{copy_at: %DateTime{} = at}}}, %{
         exchange_id: id
       }),
       do: at

  defp copy_at(_flow, _row), do: nil
end
