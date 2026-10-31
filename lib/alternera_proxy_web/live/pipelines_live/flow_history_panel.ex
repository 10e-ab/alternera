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
  alias AlterneraProxyWeb.Components.VersionList
  alias AlterneraProxyWeb.PipelinesLive.FlowHistory
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.PipelinesLive.LastMatch

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true, doc: "whose timezone the times are in"

  def sidebar(assigns) do
    history = assigns.flow.history

    assigns =
      assign(assigns,
        history: history,
        current: current(assigns.flow),
        drawn: drawn(assigns.flow)
      )

    ~H"""
    <VersionList.list
      id={@id}
      versions={@history.versions}
      drawn={@drawn}
      current={@current}
      compare={@history.compare}
      pick_event="flow_history_pick"
      compare_event="flow_history_compare"
      target={@target}
      current_user={@current_user}
      label="rev"
      hint="Click one to draw it. Tick two to compare them."
    >
      <:footer>
        <.alternera_pagination
          id={"#{@id}-history-pager"}
          current_page={@flow.history_page}
          has_next_page={@history.has_next?}
          per_page={FlowHistory.per_page()}
          page_event="flow_history_page"
          target={@target}
        />
      </:footer>
    </VersionList.list>
    """
  end

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true, doc: "whose timezone the times are in"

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
    <aside
      id={"#{@id}-history"}
      class="alternera-flow-details sm:w-[var(--flow-details-width,20rem)]"
      aria-label="Pipeline history"
    >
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
              class="alternera-segmented"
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
                class="alternera-segment px-3"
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
                class="alternera-segment px-3"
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
            <h3 class="alternera-flow-details-heading">This save</h3>
            <p class="text-xs text-gray-600 dark:text-gray-300">
              {format_at(@version.at, @current_user)} · {@version.action}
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
      <h3 class="alternera-flow-details-heading">What changed</h3>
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
    <div id={"#{@id}-history-text-diff"} class="alternera-flow-history-text">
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

  defp format_at(nil, _user), do: ""
  defp format_at(at, user), do: LastMatch.absolute_time(at, user)

  defp drawn(%{revision: %{number: number}}), do: number
  defp drawn(%{pipeline: pipeline}), do: Map.get(pipeline, :revision)

  defp current(%{revision: %{current: current}}), do: current
  defp current(flow), do: drawn(flow)

  @doc false
  def history?(flow),
    do: flow.details_tab == :history and is_map(flow.history) and FlowState.history?()
end
