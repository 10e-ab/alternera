defmodule AlterneraWeb.PipelinesLive.FlowFrame do
  @moduledoc """
  What stands around a pipeline's canvas (`FlowComponents.flow_view/1`), in
  the two places the flow is drawn.

  On the flow page (`PipelinesLive.Flow`) the app's frame holds it: the
  sections (Configuration, Tests, Alerts, Executions, History) are the
  sidebar's (`FlowSections`), the layout switch and Send request the page's
  bar's (`bar_actions/1`), and the status the bar's at the foot
  (`status/1`), beside Save. A Workbench tab has
  neither sidebar nor bar, so `flow_view/1` draws the same pieces as rows
  over the canvas (`section_row/1` for the sections).

  In both, `toolbar/1` floats over the canvas: zoom, Fit, Fullscreen and
  what the canvas shows. The `FlowCanvas` hook moves it from corner to
  corner; it is inside the canvas, so a panel beside the canvas never
  covers it.

  Under the canvas, the results strip (`FlowResults`) has the preview's
  exchange (`preview_choice/1`) and Inputs (`inputs_button/1`).

  The ids are the flow's (`id`) with a suffix, the same in both places.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.Components.ActionsMenu, only: [actions_menu: 1]
  import AlterneraWeb.Components.EnabledSwitch, only: [switch_button: 1]

  alias AlterneraWeb.Components.DivergenceChoice
  alias AlterneraWeb.EditingFeedback
  alias AlterneraWeb.PipelineNames
  alias AlterneraWeb.PipelinesLive.FlowAlerts
  alias AlterneraWeb.PipelinesLive.FlowEditing
  alias AlterneraWeb.PipelinesLive.FlowExecutions
  alias AlterneraWeb.PipelinesLive.FlowHistory
  alias AlterneraWeb.PipelinesLive.FlowInputs
  alias AlterneraWeb.PipelinesLive.FlowParallel
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.FlowTestEditing
  alias AlterneraWeb.PipelinesLive.FlowTests
  alias AlterneraWeb.PipelinesLive.FlowVersions
  alias AlterneraWeb.PipelinesLive.LastMatch
  alias AlterneraWeb.PipelinesLive.PreviewPanel
  alias AlterneraWeb.PipelinesLive.ReplayPicker
  alias AlterneraWeb.PipelinesLive.TestsPanel

  @type section :: %{
          id: String.t(),
          label: String.t(),
          icon: String.t(),
          title: String.t() | nil,
          disabled: boolean(),
          pills: [%{id: String.t(), count: pos_integer(), word: String.t(), class: String.t()}]
        }

  @doc """
  The flow's sections in order, each with what its tooltip says (why, when it
  is disabled) and its counts. `nil` for a flow not read yet (the render
  before the socket connects): every section, none to pick.
  """
  @spec sections(map() | nil) :: [section()]
  def sections(nil) do
    for {id, label, icon} <- names(),
        do: %{id: id, label: label, icon: icon, title: nil, disabled: true, pills: []}
  end

  def sections(state) do
    for {id, label, icon} <- names() do
      {title, disabled} = about(id, state)

      %{
        id: id,
        label: label,
        icon: icon,
        title: title,
        disabled: disabled,
        pills: pills(id, state)
      }
    end
  end

  defp names do
    [
      {"configuration", "Configuration", "hero-wrench-screwdriver"},
      {"tests", "Tests", "hero-beaker"},
      {"alerts", "Alerts", "hero-bell"},
      {"executions", "Executions", "hero-play"}
    ] ++ if(FlowState.history?(), do: [{"history", "History", "hero-clock"}], else: [])
  end

  defp about("configuration", _state), do: {nil, false}

  # The pipeline's tests and the run of the one picked (`FlowTests`); not
  # for a flow opened at an earlier revision.
  defp about("tests", state) do
    cond do
      FlowState.new?(state) -> {"A new pipeline has no tests until it is created", true}
      FlowHistory.opened_earlier?(state) -> {"Not at an earlier revision", true}
      true -> {"The pipeline's tests, and each one's run through the flow", false}
    end
  end

  # The pipeline's alerts and what raises them (`FlowAlerts`, `AlertsHere`):
  # rules are not part of a revision.
  defp about("alerts", state) do
    cond do
      not FlowAlerts.available?(state) ->
        {"Not for a new pipeline, nor at an earlier revision", true}

      FlowRequestDraft.draft?(state) ->
        {"The alert rules about the pipeline, to change in this draft", false}

      true ->
        {"The pipeline's alerts, and the rules and steps that raise them", false}
    end
  end

  # The pipeline's newest executions (`FlowExecutions`), each previewed on
  # the diagram.
  defp about("executions", state) do
    cond do
      FlowState.new?(state) ->
        {"A new pipeline has no executions until it is created", true}

      FlowHistory.opened_earlier?(state) ->
        {"Not at an earlier revision", true}

      FlowRequestDraft.draft?(state) ->
        {"The live pipeline's last executions, to run this draft on", false}

      true ->
        {"The pipeline's last executions, to preview or connect it to", false}
    end
  end

  # The pipeline's versions (`FlowHistory`). History draws earlier revisions
  # itself, and stays on while it does.
  defp about("history", state) do
    cond do
      FlowState.new?(state) ->
        {"A new pipeline has no history until it is created", true}

      FlowRequestDraft.draft?(state) ->
        {"What the draft changes, and every save of the pipeline", false}

      true ->
        {"Every save of the pipeline, to compare, restore or open as it was", false}
    end
  end

  defp pills("tests", state) do
    pill("failing", FlowTests.failing(state), TestsPanel.outcome_pill(:failed))
  end

  defp pills("alerts", state) do
    pill("open", state.alerts.open, "alternera-pill-orange") ++
      pill("changed", length(FlowRequestDraft.alert_rules(state)), "alternera-pill-amber")
  end

  defp pills(_id, _state), do: []

  defp pill(_word, 0, _class), do: []
  defp pill(word, count, class), do: [%{id: word, count: count, word: word, class: class}]

  @doc "The sections as a row of buttons, for a Workbench tab."
  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :state, :map, required: true
  attr :target, :any, default: nil

  def section_row(assigns) do
    ~H"""
    <div id={"#{@id}-mode"} class="alternera-segmented" role="radiogroup" aria-label="Show">
      <button
        :for={section <- sections(@state)}
        type="button"
        role="radio"
        id={"#{@id}-mode-#{section.id}"}
        aria-checked={to_string(to_string(@state.details_tab) == section.id)}
        phx-click="details_tab"
        phx-value-tab={section.id}
        phx-target={@target}
        disabled={section.disabled}
        title={section.title}
        class="alternera-segment px-3"
      >
        {section.label}
        <span
          :for={pill <- section.pills}
          id={"#{@id}-mode-#{section.id}-#{pill.id}"}
          class={["alternera-pill ml-1.5", pill.class]}
        >
          {pill.count} {pill.word}
        </span>
      </button>
    </div>
    """
  end

  @doc """
  The layout switch and Send request: the end of the page's bar, or of the
  Workbench tab's first row. Inputs is with the preview it feeds
  (`inputs_button/1`).
  """
  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :state, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true

  def bar_actions(assigns) do
    ~H"""
    <.layout_switch id={@id} state={@state} target={@target} />
    <.send_through id={@id} state={@state} target={@target} current_user={@current_user} />
    <%!-- The picked execution's request, else the chooser of the pipelines
         list (`FlowExecutions.replay/3`). --%>
    <span :if={FlowExecutions.replay_offered?(@state)} class="relative inline-flex shrink-0">
      <button
        type="button"
        id={"#{@id}-send-request"}
        phx-click="flow_execution_replay"
        phx-target={@target}
        title="Send request"
        class="alternera-btn alternera-btn-secondary alternera-btn-sm"
      >
        <.icon name="hero-paper-airplane" class="w-4 h-4" />
        <span class="alternera-bar-label ml-1">Send request</span>
      </button>
      <ReplayPicker.popover
        :if={FlowExecutions.replay_picker(@state)}
        id={"#{@id}-replay-picker"}
        picker={FlowExecutions.replay_picker(@state)}
        current_user={@current_user}
        target={@target}
      />
    </span>
    """
  end

  @doc """
  Inputs, beside the exchange the preview runs against: the results strip
  (`FlowResults`) on Configuration, the bar over the diagram on Executions
  (`FlowExecutionsPanel.mode_bar/1`), there with its reason when it is off.
  """
  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :state, :map, required: true
  attr :target, :any, default: nil

  def inputs_button(assigns) do
    assigns = assign(assigns, :inputs_off, inputs_off(assigns.state))

    ~H"""
    <button
      type="button"
      id={"#{@id}-inputs-button"}
      phx-click="preview_open_inputs"
      phx-target={@target || "##{@id}"}
      data-flow-opens-details={@id}
      disabled={@inputs_off != nil}
      title={@inputs_off || "What the preview is given: the request, parameters and context"}
      class="alternera-btn alternera-btn-secondary alternera-btn-xs shrink-0"
    >
      <.icon name="hero-adjustments-horizontal" class="mr-1 h-3.5 w-3.5" /> Inputs
      <.alternera_badge
        :if={@inputs_off == nil and FlowInputs.edited?(@state.preview)}
        id={"#{@id}-inputs-edited"}
        color="amber"
        variant="small"
        class="ml-1"
      >
        edited
      </.alternera_badge>
    </button>
    """
  end

  # Why the preview's inputs cannot be opened, nil when they can.
  defp inputs_off(state) do
    cond do
      FlowState.recorded_view?(state) ->
        "As recorded runs nothing: Preview takes inputs"

      state.preview in [nil, :none] ->
        "No exchange to preview against"

      true ->
        nil
    end
  end

  @doc """
  Horizontal, Vertical, Parallel and Text. The first two are the browser's
  alone and the hook marks the picked one of all four, so the group is kept
  out of patches (`phx-update="ignore"`); `data-flow-controls-for` names the
  canvas whose `FlowCanvas` hook answers it wherever it is drawn. `scope`
  tells the canvas toolbar's copy, for fullscreen, from the bar's.
  """
  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :state, :map, required: true
  attr :target, :any, default: nil
  attr :scope, :string, default: ""

  def layout_switch(assigns) do
    ~H"""
    <div
      id={"#{@id}#{@scope}-layout"}
      phx-update="ignore"
      data-flow-controls-for={@id}
      class="shrink-0"
    >
      <div class="alternera-segmented" role="radiogroup" aria-label="Layout">
        <button
          type="button"
          role="radio"
          aria-checked="true"
          data-flow-orientation="horizontal"
          class="alternera-segment px-2.5"
          title="Horizontal: the flow from left to right"
        >
          <.icon name="hero-arrow-long-right" class="w-4 h-4" />
          <span class="alternera-bar-label ml-1">Horizontal</span>
        </button>
        <button
          type="button"
          role="radio"
          aria-checked="false"
          data-flow-orientation="vertical"
          class="alternera-segment px-2.5"
          title="Vertical: the flow from top to bottom"
        >
          <.icon name="hero-arrow-long-down" class="w-4 h-4" />
          <span class="alternera-bar-label ml-1">Vertical</span>
        </button>
        <%!-- The editor's cards in place of the canvas (`FlowParallel`);
             the server's, so it is a push. --%>
        <button
          :if={FlowParallel.available?(@state)}
          type="button"
          role="radio"
          aria-checked={to_string(marked_layout(@state) == :parallel)}
          disabled={layouts_off(@state) != nil}
          id={"#{@id}#{@scope}-layout-parallel"}
          data-flow-layout="parallel"
          phx-click="flow_layout"
          phx-value-layout="parallel"
          phx-target={@target}
          class="alternera-segment px-2.5"
          title="Parallel: side by side, in Tests the test's columns, or else the editor's cards"
        >
          <.icon name="hero-view-columns" class="w-4 h-4" />
          <span class="alternera-bar-label ml-1">Parallel</span>
        </button>
        <%!-- The editor's text (`Editor.TextMode`): the pipeline as YAML,
             the preview beside it. --%>
        <button
          :if={FlowParallel.available?(@state)}
          type="button"
          role="radio"
          aria-checked={to_string(marked_layout(@state) == :text)}
          disabled={layouts_off(@state) != nil}
          id={"#{@id}#{@scope}-layout-text"}
          data-flow-layout="text"
          phx-click="flow_layout"
          phx-value-layout="text"
          phx-target={@target}
          class="alternera-segment px-2.5"
          title="Text: as YAML, in Tests the test, or else the pipeline"
        >
          <.icon name="hero-code-bracket" class="w-4 h-4" />
          <span class="alternera-bar-label ml-1">Text</span>
        </button>
      </div>
    </div>
    """
  end

  # Tests with no test shown: Parallel and Text lay out a test there, so
  # they have nothing to show and are disabled. The buttons sit in the
  # hook's `phx-update="ignore"` controls, so the first render sets
  # `disabled` and after that the root's `data-layouts-off` says it
  # (`FlowCanvas` applyOrientation).
  defp no_test_shown?(state),
    do: state.details_tab == :tests and FlowTestEditing.shown(state) == nil

  @doc "The layout the switch marks: in Tests, the test's own."
  @spec marked_layout(map()) :: atom()
  def marked_layout(%{details_tab: :tests} = state), do: FlowTestEditing.layout(state)

  def marked_layout(state),
    do: if(FlowParallel.version_drawn?(state), do: :canvas, else: state.layout)

  @doc "Why Parallel and Text cannot be picked, as their tooltip; nil when they can."
  @spec layouts_off(map()) :: String.t() | nil
  def layouts_off(state) do
    cond do
      no_test_shown?(state) -> "Open or create a test to see it side by side or as text"
      FlowParallel.version_drawn?(state) -> "A saved version is drawn on the diagram"
      true -> nil
    end
  end

  @doc """
  The toolbar over the canvas: its handle, zoom, Fit, Fullscreen and the
  Show menu, what the canvas draws. The handle drags it to a corner; a click
  or Enter moves it to the next one, and the browser remembers it
  (`FlowCanvas`, `assets/js/flow_toolbar.js`). Fullscreen shows only the
  canvas, so there it has the layout switch too.
  """
  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :state, :map, required: true
  attr :target, :any, default: nil

  def toolbar(assigns) do
    ~H"""
    <div
      id={"#{@id}-toolbar"}
      class="alternera-flow-toolbar"
      role="toolbar"
      aria-label="Canvas view"
      data-flow-toolbar
      data-palette-section="Flow"
    >
      <button
        type="button"
        class="alternera-flow-toolbar-grip"
        data-flow-toolbar-grip
        data-palette-exclude
        aria-label="Move the toolbar to the next corner"
        title="Drag to another corner, or click for the next one"
      >
        <span aria-hidden="true"></span>
      </button>
      <div id={"#{@id}-controls"} phx-update="ignore" class="flex items-center gap-0.5">
        <button
          type="button"
          data-flow-action="zoom-out"
          class="alternera-icon-btn"
          aria-label="Zoom out"
          title="Zoom out (-)"
        >
          <.icon name="hero-minus" class="w-4 h-4" />
        </button>
        <button
          type="button"
          data-flow-action="reset"
          data-flow-zoom-label
          data-palette-label="Actual size"
          class="alternera-flow-toolbar-text min-w-[3rem] justify-center tabular-nums"
          title="Actual size (0)"
        >
          100%
        </button>
        <button
          type="button"
          data-flow-action="zoom-in"
          class="alternera-icon-btn"
          aria-label="Zoom in"
          title="Zoom in (+)"
        >
          <.icon name="hero-plus" class="w-4 h-4" />
        </button>
        <button
          type="button"
          data-flow-action="fit"
          class="alternera-icon-btn"
          aria-label="Fit"
          title="Fit to view (F)"
        >
          <.icon name="hero-arrows-pointing-in" class="w-4 h-4" />
        </button>
        <button
          type="button"
          data-flow-action="fullscreen"
          class="alternera-icon-btn"
          title="Fullscreen (Esc leaves)"
        >
          <.icon name="hero-arrows-pointing-out" class="w-4 h-4" />
          <span class="sr-only" data-flow-fullscreen-label>Fullscreen</span>
        </button>
      </div>
      <div class="alternera-flow-fullscreen-only">
        <.layout_switch id={@id} state={@state} target={@target} scope="-toolbar" />
      </div>
      <.show_menu id={@id} state={@state} target={@target} />
    </div>
    """
  end

  # What the canvas draws besides the pipeline's own steps. The menu stays
  # open while its switches are flipped (`data-actions-keep-open`).
  attr :id, :string, required: true
  attr :state, :map, required: true
  attr :target, :any, required: true

  defp show_menu(assigns) do
    state = assigns.state

    switches =
      [
        state.wrappers != [] &&
          %{
            id: "wrappers",
            on?: state.show_wrappers?,
            event: "toggle_wrappers",
            label: "Wrappers (#{length(state.wrappers)})",
            about: "Show the pipelines that wrap this one"
          },
        state.calls != %{} &&
          %{
            id: "calls",
            on?: FlowState.all_calls_open?(state),
            event: "toggle_calls",
            label: "Called pipelines (#{map_size(state.calls)})",
            about: "Show the called pipelines inside the steps that call them"
          },
        # The selected step's result on the preview's exchange, as a card
        # under its box, beside it when vertical.
        state.details_tab in [:configuration, :executions] and is_map(state.preview) and
          %{
            id: "results",
            on?: state.show_result?,
            event: "flow_toggle_result",
            label: "Inline diff",
            about: "Show the selected step's result on the exchange under it"
          }
      ]
      |> Enum.filter(& &1)

    assigns =
      assign(assigns,
        switches: switches,
        on: Enum.count(switches, & &1.on?),
        # A private pipeline is never wrapped: nothing to say of wrappers.
        no_wrappers?: state.wrappers == [] and not FlowState.private?(state)
      )

    ~H"""
    <.actions_menu
      :if={@switches != [] or @no_wrappers?}
      id={"#{@id}-show"}
      palette_scope="Show"
      class="relative border-l border-gray-200 pl-1 dark:border-gray-600"
      width="w-64"
      trigger_class="alternera-flow-toolbar-text"
      trigger_title="What the canvas shows"
    >
      <:trigger>
        <.icon name="hero-eye" class="w-4 h-4 mr-1" />
        Show<span
          :if={@switches != []}
          class="whitespace-nowrap"
        >&nbsp;· {@on} of {length(@switches)}</span>
      </:trigger>
      <:group>
        <div data-actions-keep-open class="space-y-1 px-3 py-1.5">
          <label
            :for={switch <- @switches}
            class="flex items-center gap-2 py-1 text-sm text-gray-700 dark:text-gray-200"
          >
            <.switch_button
              id={"#{@id}-#{switch.id}"}
              checked={switch.on?}
              phx-click={switch.event}
              phx-target={@target}
              aria-label={switch.about}
            /> {switch.label}
          </label>
          <p
            :if={@no_wrappers?}
            id={"#{@id}-no-wrappers"}
            class="py-1 text-xs text-gray-500 dark:text-gray-400"
          >
            No pipeline wraps this one
          </p>
        </div>
      </:group>
    </.actions_menu>
    """
  end

  @doc """
  The status line: the saved revision, when and by whom (`FlowState.saved`),
  whether editing or not; while editing also what the draft holds and its
  save check (the buttons are `FlowComponents.edit_actions/1`); the last
  notice; on Executions the response cache switches; and that the pipeline is
  private. At the foot of the page, a row over the canvas in the Workbench.
  """
  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :state, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true

  def status(assigns) do
    ~H"""
    <div
      id={"#{@id}-status"}
      class="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-1.5 text-xs"
    >
      <.status_line id={@id} state={@state} target={@target} current_user={@current_user} />
      <.preview_choice
        :if={@state.details_tab == :executions and not FlowParallel.shown?(@state)}
        id={@id}
        state={@state}
        target={@target}
        current_user={@current_user}
      />
      <.private_tag :if={FlowState.private?(@state)} id={@id} callers={@state.callers} />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :state, :map, required: true
  attr :target, :any, required: true
  attr :current_user, :any, required: true

  defp status_line(assigns) do
    %{state: state} = assigns
    draft = state.draft
    parallel? = FlowParallel.shown?(state)

    # Parallel and Text edit in the editor, whose host says whether its
    # draft has changes, not how many; its heading guards leaving the page.
    assigns =
      assign(assigns,
        parallel?: parallel?,
        editing?: if(parallel?, do: FlowParallel.can_save?(state), else: state.editing?),
        dirty?: if(parallel?, do: state.parallel.host.dirty, else: draft != nil and draft.dirty?),
        changes: (draft && draft.changes) || 0,
        problems: if(parallel?, do: [], else: FlowEditing.problems(draft)),
        notice?: not parallel? or state.details_tab == :executions,
        saved: Map.get(state, :saved),
        request_draft: FlowRequestDraft.of(state)
      )

    ~H"""
    <%!-- `-edit-bar` while editing; `-saved-bar` when the line only names
         the saved revision. --%>
    <div
      :if={(@editing? or @saved) || @request_draft}
      id={if(@editing?, do: "#{@id}-edit-bar", else: "#{@id}-saved-bar")}
      class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1"
    >
      <span :if={@editing?} class="alternera-pill alternera-pill-amber">Editing</span>
      <%!-- A request's draft: whose it is, what it was taken from and its own
           last save. --%>
      <span
        :if={@request_draft}
        id={"#{@id}-request-draft"}
        class="text-gray-600 dark:text-gray-300"
      >
        <.link
          navigate={
            ~p"/requests/#{@request_draft.request.id}?#{[tab: "draft", tenant_id: @state.tenant_id]}"
          }
          class="font-medium text-blue-600 hover:underline dark:text-blue-400"
        >Draft of {@request_draft.request.title}</.link>
        · from version {@request_draft.draft.base_revision} · {FlowVersions.behind_words(
          @request_draft.behind
        )}<span :if={@request_draft.draft.saved_at}> · saved {LastMatch.absolute_time(
          @request_draft.draft.saved_at,
          @current_user
        )}</span><span :if={@request_draft.draft.saved_by_name}> by {@request_draft.draft.saved_by_name}</span>
        · no traffic runs it<span :if={not FlowRequestDraft.open?(@state)}> · read only: the request is closed</span>
      </span>
      <span
        :if={@saved}
        id={"#{@id}-saved-revision"}
        class="text-gray-600 dark:text-gray-300"
      >
        <span class="font-medium text-gray-900 dark:text-white">Revision {@saved.revision}</span><span :if={
          @saved.at
        }> · saved {LastMatch.absolute_time(@saved.at, @current_user)}</span><span :if={@saved.by}> by {@saved.by}</span><span
          :if={@state.details_tab == :alerts}
          id={"#{@id}-saved-alerts-note"}
        > · alert rules are not part of a revision: they take effect when saved</span>
      </span>
      <.link
        :if={@state.details_tab == :alerts}
        navigate={~p"/alerts/rules"}
        id={"#{@id}-configure-alerts"}
        class="alternera-btn alternera-btn-secondary alternera-btn-xs"
      >
        Rules
      </.link>
      <%!-- Leaving the page with changes asks the browser first
           (`UnsavedGuard`); the draft itself stays. --%>
      <div
        :if={@dirty? and not @parallel?}
        id={"#{@id}-edit-unsaved"}
        phx-hook="UnsavedGuard"
        data-message={
          if @request_draft,
            do: "This draft has unsaved changes. Leave anyway?",
            else: "This pipeline has unsaved changes in its draft. Leave anyway?"
        }
        data-survives-reload
        class="hidden"
      >
      </div>
      <span :if={@editing?} id={"#{@id}-edit-changes"} class="text-gray-600 dark:text-gray-300">
        <%= cond do %>
          <% not @dirty? -> %>
            No unsaved changes.
          <% @parallel? -> %>
            Unsaved changes in the draft.
          <% @changes == 1 -> %>
            1 unsaved change in the draft.
          <% true -> %>
            {@changes} unsaved changes in the draft.
        <% end %>
      </span>
      <span
        :if={@problems != []}
        id={"#{@id}-edit-problems"}
        class="alternera-pill alternera-pill-orange"
        title={Enum.join(@problems, "\n")}
      >
        To fix before saving: {Enum.join(@problems, "; ")}
      </span>
      <%!-- What the last action said, on this line beside the revision it
           concerns: an Info (Saved., Connected.) or a Warning (a save the
           checks warned about, each warning a line of the tooltip). An
           error keeps a row of its own below. --%>
      <span
        :if={@notice? and inline_notice?(@state.edit_notice)}
        id={"#{@id}-edit-inline-notice"}
        role="status"
        title={elem(@state.edit_notice, 1)}
        class="inline-flex min-w-0 max-w-full items-center gap-1.5 text-gray-700 dark:text-gray-200"
      >
        <span class={[
          "alternera-pill inline-flex shrink-0 items-center gap-1",
          if(elem(@state.edit_notice, 0) == :warning,
            do: "alternera-pill-amber",
            else: "alternera-pill-sky"
          )
        ]}>
          <.icon
            name={
              if(elem(@state.edit_notice, 0) == :warning,
                do: "hero-exclamation-triangle",
                else: "hero-information-circle"
              )
            }
            class="h-3.5 w-3.5"
          />
          {if elem(@state.edit_notice, 0) == :warning, do: "Warning", else: "Info"}
        </span>
        <span class="truncate">{notice_text(@state.edit_notice)}</span>
        <button
          type="button"
          id={"#{@id}-edit-inline-notice-dismiss"}
          phx-click="flow_dismiss_notice"
          phx-target={@target}
          class="alternera-icon-btn shrink-0"
          aria-label="Dismiss"
        >
          <.icon name="hero-x-mark" class="h-3 w-3" />
        </button>
      </span>
    </div>
    """
  end

  @doc """
  The exchange the preview runs against, a menu (`PreviewPanel.menu/1`),
  and for a pipeline with a response cache what the dry run does with it:
  it reads the entries (it never writes one), the switch runs it as if
  none were stored, Clear empties the saved pipeline's on this instance
  (`FlowState.clear_response_caches/1`). In the results strip
  (`FlowResults`) on Configuration. Executions previews the execution
  picked, so it has the cache's switches alone, on the status line;
  Parallel and Text have the choice in their Preview column.
  """
  attr :id, :string, required: true
  attr :state, :map, required: true
  attr :target, :any, required: true
  attr :current_user, :any, required: true

  def preview_choice(assigns) do
    %{state: state} = assigns
    preview? = state.preview not in [nil, :none]

    assigns =
      assign(assigns,
        choice?: preview? and state.details_tab == :configuration,
        caches?:
          preview? and state.details_tab in [:configuration, :executions] and
            FlowState.response_caches?(state) and not FlowState.recorded_view?(state)
      )

    ~H"""
    <div
      :if={@choice? or @caches?}
      id={"#{@id}-preview-bar"}
      class="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-1.5"
    >
      <PreviewPanel.menu
        :if={@choice?}
        dom_prefix={"#{@id}-"}
        options={FlowState.preview_options(@state)}
        selected={@state.preview_choice}
        copy_at={get_in(@state.preview, [:setup, :copy_at])}
        current_user={@current_user}
        target={@target || "##{@id}"}
      />
      <label
        :if={@caches?}
        id={"#{@id}-ignore-cache-label"}
        class="inline-flex items-center gap-2 text-gray-700 dark:text-gray-200"
        title="Run the preview as if no response were cached: every lookup misses and reads nothing"
      >
        <.switch_button
          id={"#{@id}-ignore-cache"}
          checked={FlowState.ignore_cache?(@state)}
          phx-click="flow_ignore_cache"
          phx-target={@target || "##{@id}"}
          aria-label="Ignore cached entries in the preview"
        /> Ignore cached entries
      </label>
      <button
        :if={@caches? and @state.can_write? and FlowState.saved_response_caches?(@state)}
        type="button"
        id={"#{@id}-clear-caches"}
        phx-click="flow_clear_caches"
        phx-target={@target || "##{@id}"}
        data-confirm="Clear the cached responses of the saved pipeline on this instance? Requests miss until the cache fills again; a store the cache shares by name is cleared whole."
        title="Empty the saved pipeline's response caches on this instance"
        class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
      >
        <.icon name="hero-trash" class="w-3.5 h-3.5 mr-1" /> Clear cached responses
      </button>
    </div>
    """
  end

  @doc """
  What needs an answer or a look before going on, over the canvas: the
  pipeline saved elsewhere under unsaved changes, and an error of the last
  action (an Info or a Warning is on the status line).
  """
  attr :id, :string, required: true
  attr :state, :map, required: true
  attr :target, :any, required: true
  attr :current_user, :any, default: nil

  def notices(assigns) do
    draft = assigns.state.draft

    assigns =
      assign(assigns,
        diverged: draft && draft[:diverged],
        saved: Map.get(assigns.state, :saved),
        request_draft: FlowRequestDraft.of(assigns.state)
      )

    ~H"""
    <%!-- The pipeline was saved elsewhere while the draft held unsaved
         changes (`Editing.Session`'s divergence): Take theirs or
         Overwrite, asked again in place as the editor's callout does
         (`Editor.Heading`), in whatever layout is open
         (`FlowEditing.resolve/3`). A draft with nothing unsaved follows
         such a save by itself, and the flow says so in the notice below. --%>
    <div
      :if={@state.editing? and @diverged}
      id={"#{@id}-edit-diverged"}
      role="alert"
      class="flex flex-wrap items-center gap-2 border-b border-gray-200 border-l-4 border-l-amber-500 bg-white px-3 py-1.5 text-xs text-gray-800 dark:border-gray-700 dark:bg-gray-900/60 dark:text-gray-100"
    >
      <span class="flex-1">
        {EditingFeedback.diverged_saver(@diverged, @current_user)} saved this {if @request_draft,
          do: "draft",
          else: "pipeline"}{if EditingFeedback.own_save?(
                                 @diverged,
                                 @current_user
                               ),
                               do: " on another page"} after you started editing. Your changes are not saved yet.
      </span>
      <DivergenceChoice.divergence_choice
        :if={FlowParallel.available?(@state)}
        id={"#{@id}-edit-diverged"}
        confirm={@state[:resolve_confirm]}
        events="flow"
        target={@target}
        saved_at={EditingFeedback.saved_at(@diverged[:at], @current_user)}
        size="xs"
      />
      <%!-- As recorded and a past revision draw something else than the
           draft, so the choice waits for a view that draws it. --%>
      <span :if={not FlowParallel.available?(@state)} class="text-gray-500 dark:text-gray-400">
        Leave this view to take theirs or overwrite.
      </span>
    </div>
    <div
      :if={
        @state.edit_notice &&
          not (inline_notice?(@state.edit_notice) and
                 (@state.editing? or @saved != nil or @request_draft != nil))
      }
      id={"#{@id}-edit-notice"}
      role={if elem(@state.edit_notice, 0) == :error, do: "alert", else: "status"}
      class={[
        "flex items-start gap-2 border-b border-gray-200 border-l-4 bg-white px-3 py-1.5 text-xs dark:border-gray-700 dark:bg-gray-900/60",
        case elem(@state.edit_notice, 0) do
          :error -> "border-l-orange-500 text-gray-800 dark:text-gray-100"
          :warning -> "border-l-amber-500 text-gray-800 dark:text-gray-100"
          _info -> "border-l-sky-500 text-gray-700 dark:text-gray-200"
        end
      ]}
    >
      <.icon
        :if={elem(@state.edit_notice, 0) == :warning}
        name="hero-exclamation-triangle"
        class="mt-px h-3.5 w-3.5 shrink-0 text-amber-600 dark:text-amber-400"
      />
      <span class="flex-1">{notice_text(@state.edit_notice)}</span>
      <button
        type="button"
        phx-click="flow_dismiss_notice"
        phx-target={@target}
        class="alternera-icon-btn"
        aria-label="Dismiss"
      >
        <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
      </button>
    </div>
    """
  end

  # An Info or a Warning goes on the edit bar's line; an error keeps a row.
  defp inline_notice?({kind, _text}) when kind in [:info, :warning], do: true
  defp inline_notice?(_notice), do: false

  # A save's warnings in one line: how many, then each, joined.
  defp notice_text({:warning, text}) do
    case String.split(text, "\n", trim: true) do
      [one] -> "Saved with a warning: #{one}"
      many -> "Saved with #{length(many)} warnings: #{Enum.join(many, "; ")}"
    end
  end

  defp notice_text({_kind, text}), do: text

  # A private pipeline (`Pipelines.Private`): the word, how it runs as the
  # badge's tooltip, and who calls it.
  attr :id, :string, required: true
  attr :callers, :list, required: true

  defp private_tag(assigns) do
    ~H"""
    <span id={"#{@id}-private"} class="inline-flex items-center gap-2 text-xs">
      <.alternera_badge
        color="indigo"
        title="No request reaches it: it runs only when another pipeline calls it."
      >
        Private
      </.alternera_badge>
      <span id={"#{@id}-private-callers"} class="text-gray-500 dark:text-gray-400">
        {case length(@callers) do
          0 -> "No pipeline calls it"
          1 -> "Called by 1 pipeline"
          n -> "Called by #{n} pipelines"
        end}
      </span>
    </span>
    """
  end

  # No request reaches a private pipeline, so it, or a request's draft of it,
  # is tried through a main flow that calls it (`FlowExecutions.send_through/3`).
  attr :id, :string, required: true
  attr :state, :map, required: true
  attr :target, :any, required: true
  attr :current_user, :any, required: true

  defp send_through(assigns) do
    assigns = assign(assigns, :flows, FlowExecutions.main_flows(assigns.state))

    ~H"""
    <span :if={@flows != []} id={"#{@id}-through"} class="relative inline-flex min-w-0">
      <%= case @flows do %>
        <% [flow] -> %>
          <.alternera_button
            id={"#{@id}-send-through"}
            size="sm"
            variant="secondary"
            class="min-w-0"
            title={"Send through #{flow.name}"}
            phx-click="flow_send_through"
            phx-value-pipeline={flow.id}
            phx-target={@target}
          >
            <.icon name="hero-paper-airplane" class="w-4 h-4 mr-1 shrink-0" /> Send through
            <span class="alternera-bar-label ml-1 max-w-xs truncate">
              {PipelineNames.beside(flow.name, @state.pipeline.name)}
            </span>
          </.alternera_button>
        <% flows -> %>
          <.actions_menu
            id={"#{@id}-send-through"}
            palette_scope="Send through"
            width="w-72"
          >
            <:trigger>
              <.icon name="hero-paper-airplane" class="w-4 h-4 mr-1" /> Send through
              <.icon name="hero-chevron-down" class="w-4 h-4 ml-1" />
            </:trigger>
            <:group>
              <button
                :for={flow <- flows}
                type="button"
                id={"#{@id}-send-through-#{flow.id}"}
                phx-click="flow_send_through"
                phx-value-pipeline={flow.id}
                phx-target={@target}
                class="alternera-menu-item"
              >
                <span class="truncate" title={flow.name}>
                  {PipelineNames.beside(flow.name, @state.pipeline.name)}
                </span>
              </button>
            </:group>
          </.actions_menu>
      <% end %>
      <ReplayPicker.popover
        :if={FlowExecutions.replay_picker(@state)}
        id={"#{@id}-replay-picker"}
        picker={FlowExecutions.replay_picker(@state)}
        current_user={@current_user}
        target={@target}
      />
    </span>
    """
  end
end
