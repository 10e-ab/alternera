defmodule AlterneraProxyWeb.PipelinesLive.FlowHistoryPanel do
  @moduledoc """
  The flow's **History** mode drawn (`FlowHistory` holds its state):

    * `sidebar/1`, left of the diagram: the pipeline's versions, newest
      first, 20 a page. A click on one draws the pipeline at its revision; its box
      ticks it for comparing, two ticked compare.
    * `panel/1`, in the details column while no step is picked: the
      revision drawn, what its save changed and Restore; or, comparing,
      what changed between the two, Text and Clear.
    * `text_diff/1`, in place of the diagram: the two revisions as the
      export writes them, in a line diff.
  """

  use AlterneraProxyWeb, :html

  import AlterneraProxyWeb.Components.HelpLink, only: [help_link: 1]

  alias AlterneraProxyWeb.Components.VersionDiff
  alias AlterneraProxyWeb.PipelinesLive.FlowHistory
  alias AlterneraProxyWeb.PipelinesLive.FlowState

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil

  def sidebar(assigns) do
    history = assigns.flow.history

    assigns =
      assign(assigns,
        history: history,
        current: current(assigns.flow),
        drawn: drawn(assigns.flow)
      )

    ~H"""
    <aside id={"#{@id}-history-list"} class="ap-flow-history-list" aria-label="Versions">
      <div class="border-b border-gray-200 px-3 py-2 dark:border-gray-700">
        <h2 class="text-sm font-semibold text-gray-900 dark:text-white">Versions</h2>
        <p class="text-xs text-gray-500 dark:text-gray-400">
          Click one to draw it. Tick two to compare them.
        </p>
      </div>
      <p :if={@history.versions == []} class="px-3 py-2 text-xs text-gray-500 dark:text-gray-400">
        No versions kept.
      </p>
      <ol class="min-h-0 flex-1 overflow-y-auto py-1">
        <li
          :for={version <- @history.versions}
          id={"#{@id}-history-v-#{version.id}"}
          data-revision={version.revision}
          aria-current={to_string(version.revision != nil and version.revision == @drawn)}
          class="ap-flow-history-row"
        >
          <input
            :if={version.revision}
            type="checkbox"
            id={"#{@id}-history-compare-#{version.revision}"}
            checked={version.revision in @history.compare}
            phx-click="flow_history_compare"
            phx-value-revision={version.revision}
            phx-target={@target}
            aria-label={"Compare revision #{version.revision}"}
            class="mt-0.5 rounded border-gray-300 text-blue-600 dark:border-gray-600 dark:bg-gray-800"
          />
          <button
            type="button"
            id={"#{@id}-history-pick-#{version.revision || version.id}"}
            phx-click="flow_history_pick"
            phx-value-revision={version.revision}
            phx-target={@target}
            disabled={is_nil(version.revision)}
            title={if is_nil(version.revision), do: "Saved before revisions were kept: not drawn"}
            class="min-w-0 flex-1 text-left"
          >
            <span class="flex items-center gap-1.5">
              <span class="text-sm font-semibold tabular-nums text-gray-900 dark:text-white">
                {if version.revision, do: "rev #{version.revision}", else: "—"}
              </span>
              <.alternera_badge color={action_colour(version.action)}>
                {version.action}
              </.alternera_badge>
              <.alternera_badge :if={version.revision == @current} color="sky">
                current
              </.alternera_badge>
            </span>
            <span class="block text-xs tabular-nums text-gray-500 dark:text-gray-400">
              {format_at(version.at)} · {fields_text(version.fields)}
            </span>
          </button>
        </li>
      </ol>
      <.alternera_pagination
        id={"#{@id}-history-pager"}
        current_page={@flow.history_page}
        has_next_page={@history.has_next?}
        per_page={FlowHistory.per_page()}
        page_event="flow_history_page"
        target={@target}
      />
    </aside>
    """
  end

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil

  def panel(assigns) do
    history = assigns.flow.history
    drawn = drawn(assigns.flow)

    assigns =
      assign(assigns,
        history: history,
        diff: history.diff,
        drawn: drawn,
        current: current(assigns.flow),
        version: FlowHistory.drawn_version(history, drawn)
      )

    ~H"""
    <%!-- Narrower than a step's details: the versions take the left. --%>
    <aside id={"#{@id}-history"} class="ap-flow-details sm:w-80" aria-label="Pipeline history">
      <div class="flex items-start gap-2 border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="min-w-0 flex-1">
          <h2 class="text-base font-semibold text-gray-900 dark:text-white">
            <%= if @diff do %>
              Revision {@diff.from} → {@drawn}
            <% else %>
              Revision {@drawn}
            <% end %>
          </h2>
          <p class="text-xs text-gray-500 dark:text-gray-400">
            <%= cond do %>
              <% @diff && @flow.layout == :text -> %>
                What changed from revision {@diff.from} to {@drawn}, line by line.
              <% @diff -> %>
                The diagram draws revision {@drawn}, marked with what changed since revision {@diff.from}.
              <% @drawn == @current -> %>
                The pipeline as it is saved now.
              <% true -> %>
                The pipeline as it was saved then: read only.
            <% end %>
          </p>
        </div>
        <.help_link topic={:pipeline_flow} />
      </div>
      <div class="min-h-0 flex-1 space-y-4 overflow-y-auto px-4 py-3 text-sm">
        <%= if @diff do %>
          <div class="flex flex-wrap items-center gap-2">
            <%!-- The Text layout's comparison is always the text. --%>
            <div
              :if={@flow.layout != :text}
              class="ap-segmented"
              role="radiogroup"
              aria-label="Show the comparison as"
            >
              <button
                type="button"
                role="radio"
                id={"#{@id}-history-diagram"}
                aria-checked={to_string(not @history.text?)}
                phx-click={if @history.text?, do: "flow_history_text"}
                phx-target={@target}
                class="ap-segment px-3"
                title="The comparison marked on the diagram, or in Parallel on the editor"
              >
                UI
              </button>
              <button
                type="button"
                role="radio"
                id={"#{@id}-history-text"}
                aria-checked={to_string(@history.text?)}
                phx-click={if not @history.text?, do: "flow_history_text"}
                phx-target={@target}
                class="ap-segment px-3"
              >
                Text
              </button>
            </div>
            <.alternera_button
              id={"#{@id}-history-clear"}
              variant="secondary"
              size="xs"
              phx-click="flow_history_clear"
              phx-target={@target}
            >
              Clear
            </.alternera_button>
          </div>
          <.diff_summary id={@id} diff={@diff} />
        <% else %>
          <section :if={@version} id={"#{@id}-history-version"}>
            <h3 class="ap-flow-details-heading">This save</h3>
            <p class="text-xs text-gray-600 dark:text-gray-300">
              {format_at(@version.at)} · {@version.action}
            </p>
            <p
              :if={@version.fields != []}
              class="mt-1 font-mono text-xs text-gray-700 dark:text-gray-200"
            >
              {Enum.join(@version.fields, ", ")}
            </p>
          </section>
          <section :if={@history.can_restore? and @drawn != @current}>
            <.alternera_button
              id={"#{@id}-history-restore"}
              variant="warning"
              size="sm"
              phx-click="flow_history_restore"
              phx-value-revision={@drawn}
              phx-target={@target}
              data-confirm={"Save revision #{@drawn} as the pipeline? It becomes a new revision; nothing is lost."}
            >
              <.icon name="hero-arrow-uturn-left" class="w-4 h-4 mr-1" /> Restore revision {@drawn}
            </.alternera_button>
          </section>
          <p class="text-xs text-gray-500 dark:text-gray-400">
            Click a step for its details. Tick two versions to see what changed between them.
          </p>
        <% end %>
      </div>
    </aside>
    """
  end

  # What changed between the two compared: steps by mark, the ones
  # removed, the pipeline's settings and its match.
  attr :id, :string, required: true
  attr :diff, :map, required: true

  defp diff_summary(assigns) do
    counts = Enum.frequencies(Map.values(assigns.diff.nodes))
    assigns = assign(assigns, :counts, counts)

    ~H"""
    <section id={"#{@id}-history-diff"} class="space-y-2">
      <h3 class="ap-flow-details-heading">What changed</h3>
      <p
        :if={@diff.nodes == %{} and @diff.removed == [] and @diff.meta == [] and not @diff.match?}
        class="text-xs text-gray-500 dark:text-gray-400"
      >
        No change to the steps, the match or the settings.
      </p>
      <div :if={@counts != %{}} class="flex flex-wrap gap-1.5">
        <.diff_badge :for={{mark, count} <- Enum.sort(@counts)} mark={mark} count={count} />
      </div>
      <div :if={@diff.removed != []} id={"#{@id}-history-removed"}>
        <p class="text-xs font-medium text-gray-700 dark:text-gray-200">Removed</p>
        <p class="font-mono text-xs text-gray-600 dark:text-gray-300">
          {Enum.map_join(@diff.removed, ", ", &"#{&1.name} (#{&1.id})")}
        </p>
      </div>
      <div :if={@diff.match?} id={"#{@id}-history-match"}>
        <p class="text-xs font-medium text-gray-700 dark:text-gray-200">The match changed</p>
      </div>
      <div :if={@diff.meta != []} id={"#{@id}-history-meta"}>
        <p class="text-xs font-medium text-gray-700 dark:text-gray-200">Settings changed</p>
        <p class="font-mono text-xs text-gray-600 dark:text-gray-300">
          {Enum.map_join(@diff.meta, ", ", &to_string/1)}
        </p>
      </div>
    </section>
    """
  end

  @doc "A step's mark in a comparison, in words: added, changed or moved."
  attr :mark, :atom, required: true
  attr :count, :integer, default: nil
  attr :rest, :global

  def diff_badge(assigns) do
    ~H"""
    <.alternera_badge color={mark_colour(@mark)} {@rest}>
      {if @count, do: "#{@count} #{@mark}", else: @mark}
    </.alternera_badge>
    """
  end

  defp mark_colour(:added), do: "sky"
  defp mark_colour(:changed), do: "amber"
  defp mark_colour(:moved), do: "gray"
  defp mark_colour(:removed), do: "orange"

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true

  def text_diff(assigns) do
    history = assigns.flow.history
    [older, newer] = Enum.sort(history.compare)
    assigns = assign(assigns, lines: history.text || [], older: older, newer: newer)

    ~H"""
    <div id={"#{@id}-history-text-diff"} class="ap-flow-history-text">
      <p class="mb-2 text-xs text-gray-500 dark:text-gray-400">
        Revision {@older} → {@newer}, as the export writes them (without the tests).
      </p>
      <p :if={@lines == []} class="text-xs text-gray-500 dark:text-gray-400">
        The two revisions read the same.
      </p>
      <VersionDiff.diff_lines :if={@lines != []} lines={@lines} />
    </div>
    """
  end

  @doc "The removed steps, over the diagram, while comparing."
  attr :id, :string, required: true
  attr :flow, :map, required: true

  def removed_bar(assigns) do
    ~H"""
    <div
      :if={@flow.history && @flow.history.diff && @flow.history.diff.removed != []}
      id={"#{@id}-history-removed-bar"}
      class="flex flex-wrap items-center gap-2 border-b border-gray-200 border-l-4 border-l-orange-500 bg-white px-3 py-1.5 text-xs text-gray-700 dark:border-gray-700 dark:bg-gray-900/60 dark:text-gray-200"
    >
      <.diff_badge mark={:removed} />
      <span>
        Since revision {@flow.history.diff.from}:
        <span class="font-mono">
          {Enum.map_join(@flow.history.diff.removed, ", ", &"#{&1.name} (#{&1.id})")}
        </span>
      </span>
    </div>
    """
  end

  @doc "The revision panel's tab, while a pick shares the column: what it shows."
  @spec revision_label(map()) :: String.t()
  def revision_label(%{history: %{diff: %{from: from}}} = flow),
    do: "Revision #{from} → #{drawn(flow)}"

  def revision_label(flow), do: "Revision #{drawn(flow)}"

  defp action_colour(:create), do: "green"
  defp action_colour(:destroy), do: "red"
  defp action_colour(_update), do: "blue"

  defp fields_text([]), do: "no field changed"
  defp fields_text([_one]), do: "1 field"
  defp fields_text(fields), do: "#{length(fields)} fields"

  defp format_at(nil), do: ""
  defp format_at(at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M")

  defp drawn(%{revision: %{number: number}}), do: number
  defp drawn(%{pipeline: pipeline}), do: Map.get(pipeline, :revision)

  defp current(%{revision: %{current: current}}), do: current
  defp current(flow), do: drawn(flow)

  @doc false
  def history?(flow),
    do: flow.details_tab == :history and is_map(flow.history) and FlowState.history?()
end
