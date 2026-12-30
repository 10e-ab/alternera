defmodule AlterneraWeb.PipelinesLive.FlowHistoryPanel do
  @moduledoc """
  The flow's **History** mode drawn (`FlowHistory` holds its state):

    * `sidebar/1`, left of the diagram: the pipeline's versions, newest
      first, 20 a page. A click on one draws the pipeline at its revision; its box
      ticks it for comparing, two ticked compare.
    * `panel/1`, in the details column while no step is picked: the
      revision drawn, what its save changed and Restore; or, comparing,
      what changed between the two, Text and Clear.
      In a request's draft the draft is the top version, and the panel says
      what it changes, whether the pipeline was saved since it was made, and
      offers neither Restore nor a task link (`FlowHistory`).
    * `text_diff/1`, in place of the diagram: the two revisions as the
      export writes them, in a line diff.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.Components.HelpLink, only: [help_link: 1]

  alias Alternera.Accounts.MemberName
  alias AlterneraWeb.AlertRuleChanges
  alias AlterneraWeb.Components.VersionDiff
  alias AlterneraWeb.Components.VersionList
  alias AlterneraWeb.DraftUpToDate
  alias AlterneraWeb.PipelinesLive.FlowEditing
  alias AlterneraWeb.PipelinesLive.FlowHistory
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.LastMatch

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true, doc: "whose timezone the times are in"

  def sidebar(assigns) do
    history = assigns.flow.history

    assigns =
      assign(assigns,
        history: history,
        versions: draft_version(assigns.flow) ++ history.versions,
        current: FlowHistory.current(assigns.flow),
        drawn: FlowHistory.drawn_revision(assigns.flow)
      )

    ~H"""
    <VersionList.list
      id={@id}
      versions={@versions}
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
      <:note :let={version}>
        <span
          :if={links = version.revision && Map.get(@history.tasks, version.revision)}
          class="block truncate text-xs text-gray-500 dark:text-gray-400"
        >
          For {Enum.map_join(links, ", ", &task_title/1)}
        </span>
      </:note>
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

  # The request's draft as the top version, on every page.
  defp draft_version(flow) do
    case FlowRequestDraft.row(flow) do
      nil ->
        []

      draft ->
        [
          %{
            id: "draft",
            revision: :draft,
            title: "Draft",
            action: nil,
            at: draft.saved_at || draft.updated_at,
            fields: [],
            detail: "from rev #{draft.base_revision}"
          }
        ]
    end
  end

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true, doc: "whose timezone the times are in"

  def panel(assigns) do
    history = assigns.flow.history
    drawn = FlowHistory.drawn_revision(assigns.flow)

    assigns =
      assign(assigns,
        history: history,
        diff: history.diff,
        drawn: drawn,
        current: FlowHistory.current(assigns.flow),
        entry: FlowRequestDraft.of(assigns.flow),
        alert_rules:
          if(drawn == :draft, do: FlowRequestDraft.alert_rules(assigns.flow), else: []),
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
            {revision_label(@flow)}
          </h2>
          <p class="text-xs text-gray-500 dark:text-gray-400">
            <%= cond do %>
              <% @drawn == :draft && @diff -> %>
                What the draft changes since revision {@diff.from}.
              <% @drawn == :draft -> %>
                The request's draft.
              <% @diff && @flow.layout == :text -> %>
                What changed from revision {@diff.from} to {@drawn}, line by line.
              <% @diff -> %>
                Revision {@drawn}, marked with what changed since revision {@diff.from}.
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
        <.pipeline_moved
          :if={@drawn == :draft and @entry.behind > 0}
          id={@id}
          entry={@entry}
          from={@diff && @diff.from}
          offer?={FlowEditing.can_edit?(@flow) and FlowRequestDraft.behind?(@flow)}
        />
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
          <.diff_summary id={@id} diff={@diff} target={@target} alert_rules={@alert_rules} />
          <.made_for
            :if={@drawn != :draft}
            id={@id}
            links={range_links(@history.tasks, @diff.from, @drawn)}
            title="Made for"
            empty="No task: none of these saves was linked to one."
          />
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
          <.made_for
            :if={@drawn != :draft}
            id={@id}
            links={Map.get(@history.tasks, @drawn, [])}
            title="Made for"
            empty="No task."
            revision={@drawn}
            can_link={@history.can_restore?}
            choices={@history.task_choices}
            target={@target}
          />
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

  attr :id, :string, required: true
  attr :entry, :map, required: true
  attr :from, :any, required: true, doc: "the revision the draft is compared with"
  attr :offer?, :boolean, required: true

  # The pipeline was saved since the draft was made: those changes are not
  # the draft's.
  defp pipeline_moved(assigns) do
    ~H"""
    <div id={"#{@id}-history-behind"} class="space-y-2 text-xs text-gray-700 dark:text-gray-200">
      <p>
        The pipeline was saved {if @entry.behind == 1, do: "once", else: "#{@entry.behind} times"} since the draft was made.
        <%= if is_integer(@from) and @from > @entry.draft.base_revision do %>
          What those saves added shows here as if the draft had taken it away.
        <% else %>
          Those changes are not shown here.
        <% end %>
      </p>
      <DraftUpToDate.button
        :if={@offer?}
        id={"#{@id}-history-up-to-date"}
        for={"#{@id}-update"}
        size="xs"
      />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :links, :list, required: true
  attr :title, :string, required: true
  attr :empty, :string, required: true
  attr :revision, :integer, default: nil, doc: "the revision drawn, to link it; nil compares"
  attr :can_link, :boolean, default: false
  attr :choices, :list, default: nil, doc: "the tasks to pick from, once the picker is opened"
  attr :target, :any, default: nil

  # The tasks the drawn revision (or the compared range) was made for
  # (`Work.PipelineChanges`), each linked to the task and its request; an
  # editor takes a link away or links another task.
  defp made_for(assigns) do
    ~H"""
    <section id={"#{@id}-history-tasks"}>
      <h3 class="alternera-flow-details-heading">{@title}</h3>
      <p :if={@links == []} class="text-xs text-gray-500 dark:text-gray-400">{@empty}</p>
      <ul :if={@links != []} class="space-y-1.5">
        <li :for={link <- @links} id={"#{@id}-history-task-#{link.id}"} class="flex items-start gap-2">
          <div class="min-w-0 flex-1 text-xs">
            <.link
              navigate={"/work?task=#{link.task_id}"}
              class="alternera-open-link"
              id={"#{@id}-history-task-#{link.id}-open"}
            >
              {task_title(link)}
            </.link>
            <span
              :if={link.task && link.task.intake}
              class="block text-gray-500 dark:text-gray-400"
            >
              in
              <.link navigate={"/requests/#{link.task.intake_id}"} class="alternera-open-link">
                {link.task.intake.title}
              </.link>
            </span>
            <span :if={link.how == :by_hand} class="block text-gray-500 dark:text-gray-400">
              Linked by {if(link.linked_by, do: MemberName.shown(link.linked_by), else: "someone")}
            </span>
          </div>
          <button
            :if={@can_link and @revision}
            type="button"
            class="alternera-icon-btn"
            id={"#{@id}-history-task-#{link.id}-unlink"}
            phx-click="flow_history_unlink"
            phx-value-id={link.id}
            phx-target={@target}
            aria-label={"Take the link to #{task_title(link)} away"}
            title="Not made for this task"
          >
            <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
          </button>
        </li>
      </ul>
      <%= cond do %>
        <% not @can_link or is_nil(@revision) -> %>
        <% is_nil(@choices) -> %>
          <button
            type="button"
            class="alternera-link-btn mt-2"
            id={"#{@id}-history-task-choose"}
            phx-click="flow_history_choose_task"
            phx-target={@target}
          >
            Link to a task
          </button>
        <% true -> %>
          <form
            id={"#{@id}-history-task-form"}
            phx-submit="flow_history_link"
            phx-target={@target}
            class="mt-2 flex items-center gap-2"
          >
            <input type="hidden" name="revision" value={@revision} />
            <select
              name="task_id"
              id={"#{@id}-history-task-pick"}
              class="alternera-input-xs min-w-0 flex-1"
              aria-label={"The task revision #{@revision} was made for"}
            >
              <option value="">Pick a task…</option>
              <option
                :for={task <- @choices}
                value={task.id}
                disabled={Enum.any?(@links, &(&1.task_id == task.id))}
              >
                {task.title}{if task.intake, do: " · #{task.intake.title}"}
              </option>
            </select>
            <button type="submit" class="alternera-btn alternera-btn-secondary alternera-btn-xs">
              Link
            </button>
            <button
              type="button"
              id={"#{@id}-history-task-cancel"}
              class="alternera-btn alternera-btn-outline alternera-btn-xs"
              phx-click="flow_history_cancel_task"
              phx-target={@target}
            >
              Cancel
            </button>
          </form>
      <% end %>
    </section>
    """
  end

  defp task_title(%{task: %{title: title}}), do: title
  defp task_title(_link), do: "a task you cannot see"

  # The links of the saves after `from` up to `to`, one per task.
  defp range_links(tasks, from, to) do
    tasks
    |> Enum.filter(fn {revision, _links} -> revision > from and revision <= to end)
    |> Enum.flat_map(&elem(&1, 1))
    |> Enum.uniq_by(& &1.task_id)
  end

  # What changed between the two compared: steps by mark, the ones
  # removed, the pipeline's settings and its match.
  attr :id, :string, required: true
  attr :diff, :map, required: true
  attr :target, :any, default: nil
  attr :alert_rules, :list, default: [], doc: "the alert rules the draft drawn changes"

  defp diff_summary(assigns) do
    counts = Enum.frequencies(Map.values(assigns.diff.nodes))
    assigns = assign(assigns, :counts, counts)

    ~H"""
    <section id={"#{@id}-history-diff"} class="space-y-2">
      <h3 class="alternera-flow-details-heading">What changed</h3>
      <p
        :if={FlowHistory.unmarked?(@diff)}
        id={"#{@id}-history-unchanged"}
        class="text-xs text-gray-500 dark:text-gray-400"
      >
        {if @diff[:same?],
          do: "Nothing: the draft is the same as revision #{@diff.from}.",
          else: "No change to the steps, the match or the settings."}
      </p>
      <div :if={@alert_rules != []} id={"#{@id}-history-alert-rules"}>
        <p class="text-xs font-medium text-gray-700 dark:text-gray-200">Alert rules</p>
        <ul class="mt-1 space-y-1">
          <li :for={rule <- @alert_rules} class="text-xs">
            <button
              type="button"
              class="alternera-link-btn text-left"
              phx-click="details_tab"
              phx-value-tab="alerts"
              phx-target={@target}
            >
              {rule.name}
            </button>
            <AlertRuleChanges.badge kind={rule.kind} class="ml-1" />
            <span :if={rule.fields != []} class="block text-gray-600 dark:text-gray-300">
              {Enum.join(AlertRuleChanges.field_words(rule.fields), ", ")}
            </span>
          </li>
        </ul>
      </div>
      <div :if={@counts != %{}} class="flex flex-wrap gap-1.5">
        <.diff_badge :for={{mark, count} <- Enum.sort(@counts)} mark={mark} count={count} />
      </div>
      <%!-- Each marked step by name, with what changed in it: the diagram's
           marks are too small to read zoomed out. A click picks the step. --%>
      <ul :if={Map.get(@diff, :steps, []) != []} id={"#{@id}-history-steps"} class="space-y-1">
        <li :for={step <- @diff.steps} id={"#{@id}-history-step-#{step.path}"} class="text-xs">
          <button
            type="button"
            class="alternera-link-btn text-left"
            phx-click="select_node"
            phx-value-path={step.path}
            phx-target={@target}
          >
            {step.name}
          </button>
          <.diff_badge mark={step.mark} class="ml-1" />
          <span
            :if={step.what != []}
            class="block font-mono text-gray-600 dark:text-gray-300"
          >
            {Enum.join(step.what, ", ")}
          </span>
        </li>
      </ul>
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
    assigns = assign(assigns, lines: history.text || [], label: revision_label(assigns.flow))

    ~H"""
    <div id={"#{@id}-history-text-diff"} class="alternera-flow-history-text">
      <p class="mb-2 text-xs text-gray-500 dark:text-gray-400">
        {@label}, as the export writes them (without the tests).
      </p>
      <p :if={@lines == []} class="text-xs text-gray-500 dark:text-gray-400">
        The two read the same.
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
  def revision_label(%{history: %{diff: %{from: from}}} = flow) do
    case FlowHistory.drawn_revision(flow) do
      :draft -> "Revision #{from} → draft"
      revision -> "Revision #{from} → #{revision}"
    end
  end

  def revision_label(flow) do
    case FlowHistory.drawn_revision(flow) do
      :draft -> "Draft"
      revision -> "Revision #{revision}"
    end
  end

  defp format_at(nil, _user), do: ""
  defp format_at(at, user), do: LastMatch.absolute_time(at, user)

  @doc false
  def history?(flow),
    do: flow.details_tab == :history and is_map(flow.history) and FlowState.history?()
end
