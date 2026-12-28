defmodule AlterneraWeb.PipelinesLive.FlowComponents do
  @moduledoc """
  Draws a pipeline's flow (`PipelinesLive.FlowState`): the toolbar, the
  canvas and the details of the step picked, for the flow page
  (`PipelinesLive.Flow`) and the Workbench's flow tab
  (`Workbench.PipelineFlowItem`).

  The canvas is nested flexbox (`alternera-flow-*` in `assets/css/app.css`);
  panning, zooming, fit, fullscreen and the orientation are the
  `FlowCanvas` hook's (`assets/js/hooks/flow_canvas.js`), which pushes
  `select_node` to whoever owns the canvas. The other events, with
  `target` as their `phx-target`: `close_node` and `toggle_wrappers`.

  With the wrappers drawn, each wrapper is a frame whose Continue step
  leads into the next one, the pipeline itself innermost, as a request
  passes through them. The links (a Call step's callee, a wrapper, Edit)
  carry `data-workbench-open`, so a click opens a tab; their `href` is
  the page.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.Components.ActionsMenu, only: [actions_menu: 1]
  import AlterneraWeb.Components.EnabledSwitch, only: [switch_button: 1]
  import AlterneraWeb.Components.HelpLink, only: [help_link: 1]

  alias Alternera.Pipelines.ApiDefinitions.AccessTable
  alias Alternera.Pipelines.ContextDeclarations
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Nesting
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.PreviewInputs
  alias Alternera.Pipelines.Releases
  alias AlterneraWeb.AlertsHere
  alias AlterneraWeb.Components.DivergenceChoice
  alias AlterneraWeb.Components.HostPatternField
  alias AlterneraWeb.Components.HttpExchangeComponents
  alias AlterneraWeb.Components.PipelineExecutionComponents
  alias AlterneraWeb.DraftUpToDate
  alias AlterneraWeb.EditingFeedback
  alias AlterneraWeb.Live.Shared.PipelineEditorHost
  alias AlterneraWeb.PipelineNames
  alias AlterneraWeb.PipelinesLive.ClampBox
  alias AlterneraWeb.PipelinesLive.EditingPresence
  alias AlterneraWeb.PipelinesLive.Editor.AccessFields
  alias AlterneraWeb.PipelinesLive.Editor.StepFields
  alias AlterneraWeb.PipelinesLive.ExchangePairs
  alias AlterneraWeb.PipelinesLive.FlowAddPanel
  alias AlterneraWeb.PipelinesLive.FlowAlerts
  alias AlterneraWeb.PipelinesLive.FlowEditing
  alias AlterneraWeb.PipelinesLive.FlowExecutionMode
  alias AlterneraWeb.PipelinesLive.FlowExecutions
  alias AlterneraWeb.PipelinesLive.FlowExecutionsPanel
  alias AlterneraWeb.PipelinesLive.FlowGraph
  alias AlterneraWeb.PipelinesLive.FlowHistory
  alias AlterneraWeb.PipelinesLive.FlowHistoryPanel
  alias AlterneraWeb.PipelinesLive.FlowInputs
  alias AlterneraWeb.PipelinesLive.FlowMatchPanel
  alias AlterneraWeb.PipelinesLive.FlowParallel
  alias AlterneraWeb.PipelinesLive.FlowPipelinePanel
  alias AlterneraWeb.PipelinesLive.FlowRequest
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowRequestForm
  alias AlterneraWeb.PipelinesLive.FlowRuns
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.FlowStepChanges
  alias AlterneraWeb.PipelinesLive.FlowTestEditing
  alias AlterneraWeb.PipelinesLive.FlowTestFacts
  alias AlterneraWeb.PipelinesLive.FlowTests
  alias AlterneraWeb.PipelinesLive.FlowTestSidebar
  alias AlterneraWeb.PipelinesLive.FlowTestsPanel
  alias AlterneraWeb.PipelinesLive.FlowTimings
  alias AlterneraWeb.PipelinesLive.FlowVersions
  alias AlterneraWeb.PipelinesLive.LastMatch
  alias AlterneraWeb.PipelinesLive.OnErrorRaises
  alias AlterneraWeb.PipelinesLive.PreviewPanel
  alias AlterneraWeb.PipelinesLive.RenameWizard
  alias AlterneraWeb.PipelinesLive.ReplayPicker
  alias AlterneraWeb.PipelinesLive.ResponsesList
  alias AlterneraWeb.PipelinesLive.TestsPanel
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers

  @doc """
  The Workbench key of a pipeline's flow tab, previewing `exchange_id`
  (the editor's preview exchange, an exchange's executions) when given,
  at `revision:`, in edit mode with `edit: true`, on Executions with
  `tab: :executions`, and with the step `step:` brought into view, when
  given (`flow_path/3`). `request_draft:` (a request's id) is the tab of
  that request's draft of the pipeline, `tab: :tests` on its Tests. The third argument may be the linking flow's tab
  instead: Executions links to Executions, any other tab to Configuration.
  """
  @spec workbench_key(String.t(), String.t() | nil, keyword() | atom()) :: String.t()
  def workbench_key(pipeline_id, exchange_id \\ nil, opts \\ []) do
    opts = flow_options(opts)

    "pipeline-flow:#{pipeline_id}" <>
      flow_query(exchange_id, Keyword.take(opts, [:revision, :request_draft, :edit, :tab, :step]))
  end

  @doc """
  The Workbench key of a new pipeline's flow tab, seeded as `seed` says
  (`%{"from_exchange" => id}` or `%{"from_operation" => value}`,
  `FlowState.seed_params/1`); `new_flow_path/1`
  is its page.
  """
  @spec new_workbench_key(map()) :: String.t()
  def new_workbench_key(seed \\ %{}), do: "pipeline-flow:new" <> seed_query(seed)

  @doc "The page of a new pipeline's flow, seeded as `seed` says (`new_workbench_key/1`)."
  @spec new_flow_path(map()) :: String.t()
  def new_flow_path(seed \\ %{}), do: "/pipelines/new/flow" <> seed_query(seed)

  defp seed_query(seed) do
    case FlowState.seed_params(seed) do
      none when none == %{} -> ""
      params -> "?" <> URI.encode_query(params)
    end
  end

  @doc """
  The flow page of a pipeline: the address a flow link holds, and its
  `href` for a new browser tab.

  `revision:` draws the pipeline as it was at that revision (what an
  exchange recorded it ran at, `Pipelines.Revisions`), `tenant_id:` is the
  tab's tenant, where a deleted pipeline's versions are read, and `edit: true`
  opens it in edit mode (`FlowEditing.open_to_edit/2`), for the list's pen, and
  `tab: :executions` on that tab, read-only, for a link from an exchange or
  from another flow's Executions, `step:` brings that step into view
  (`FlowParallel.show_step/3`), and `test:` opens Tests with that test
  picked (`FlowTests.open_test/3`, a test just saved from an execution
  elsewhere), `request_draft:` (a request's id) that request's draft of the
  pipeline (`FlowRequestDraft`). The third argument may be the linking
  flow's tab, as `workbench_key/3` takes it.
  """
  @spec flow_path(String.t(), String.t() | nil, keyword() | atom()) :: String.t()
  def flow_path(pipeline_id, exchange_id \\ nil, opts \\ []),
    do: "/pipelines/#{pipeline_id}/flow" <> flow_query(exchange_id, flow_options(opts))

  # A link from Executions opens the other flow's Executions, on the same
  # exchange: a called pipeline's run there, its caller's, its wrapper's.
  # From any other tab, whichever there are, it opens the other flow's
  # Configuration: Tests, Alerts and History are the linking pipeline's own.
  defp flow_options(:executions), do: [tab: :executions]
  defp flow_options(tab) when is_atom(tab), do: []

  defp flow_options(opts) when is_list(opts), do: opts

  defp flow_query(exchange_id, opts) do
    query =
      Enum.filter(
        [
          {"exchange", exchange_id},
          {"revision", revision_string(Keyword.get(opts, :revision))},
          {"request_draft", Keyword.get(opts, :request_draft)},
          {"tenant_id", Keyword.get(opts, :tenant_id)},
          {"edit", if(Keyword.get(opts, :edit), do: "true")},
          {"pipeline_tab", if(Keyword.get(opts, :tab), do: to_string(Keyword.get(opts, :tab)))},
          {"step", Keyword.get(opts, :step)},
          {"pipeline_test", Keyword.get(opts, :test)}
        ],
        fn {_key, value} -> is_binary(value) and value != "" end
      )

    if query == [], do: "", else: "?" <> URI.encode_query(query)
  end

  defp revision_string(revision) when is_integer(revision) and revision > 0,
    do: Integer.to_string(revision)

  defp revision_string(_none), do: nil

  @doc """
  Whether anyone but the user is in the flow's draft, for
  `frame_presence/1`: the diagram's draft, or in the Parallel and Text
  layouts the editor's (`Editor.SessionBridge.tell_presence/1`).
  """
  @spec frame_presence?(map()) :: boolean()
  def frame_presence?(state) do
    case frame_participants(state) do
      nil -> false
      {participants, me} -> Enum.any?(participants, &(&1.id != me))
    end
  end

  attr :id, :string, required: true, doc: "the flow's id"
  attr :state, :map, required: true

  @doc "Who is in the draft, for the Workbench's title row."
  def frame_presence(assigns) do
    {participants, me} = frame_participants(assigns.state) || {[], nil}
    assigns = assign(assigns, participants: participants, me: me)

    ~H"""
    <EditingPresence.header
      id_prefix={"#{@id}-editing"}
      participants={@participants}
      me={@me}
      noun="pipeline"
    />
    """
  end

  defp frame_participants(state) do
    if FlowParallel.parallel?(state) do
      case state.parallel do
        %{presence: %{participants: participants, me: me}} -> {participants, me}
        _none -> nil
      end
    else
      # The diagram has no participant of its own (it edits as the user's,
      # `Session.participant_of/3`, which may be another window's): everyone but
      # this page's own editors.
      case state.draft do
        %{participants: participants} = draft ->
          own = Map.get(draft, :own, [])
          {Enum.reject(participants, &(&1.id in own)), nil}

        _none ->
          nil
      end
    end
  end

  attr :id, :string, required: true, doc: "the DOM id of the hook element, and every id's prefix"
  attr :state, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, required: true

  attr :host_tag, :string,
    default: nil,
    doc: "the Workbench tab's key, for the Parallel editor's messages (nil on the page)"

  attr :dom_prefix, :string,
    default: "",
    doc: "the Workbench pane's prefix of the Parallel editor"

  attr :sync_url, :string,
    default: nil,
    doc: """
    where the `FlowCanvas` hook keeps the layout drawn as the address's
    `?pipeline_layout=`: `"page"` (the flow page patches it in, `flow_url_layout`)
    or `"browser"` (the Workbench: the browser's address, the page under it).
    Not for a flow that offers no Parallel or Text (an earlier revision):
    what it draws is no choice of the user's, and would
    put theirs out of the address
    """

  attr :url_orientation, :string,
    default: nil,
    doc: "`horizontal` or `vertical` when the URL named it, over the browser's remembered one"

  attr :presence_in_frame?, :boolean,
    default: false,
    doc: "the frame draws `frame_presence/1` in its title row (the Workbench, unsplit)"

  def flow_view(assigns) do
    assigns =
      assign(assigns,
        frames: wrapper_frames(assigns.state),
        pair_lines: canvas_pair_lines(assigns.state),
        # A request's draft has no Alerts of its own.
        request_draft?: FlowRequestDraft.draft?(assigns.state),
        tabbed?: tabbed?(assigns.state),
        test_editing?: FlowTestEditing.open?(assigns.state),
        test_layout: FlowTestEditing.layout(assigns.state),
        test_sidebar?:
          FlowTestEditing.shown(assigns.state) != nil and
            FlowTestEditing.layout(assigns.state) == :canvas,
        # The editor is kept, hidden, while History draws a version.
        editor?: FlowParallel.parallel?(assigns.state),
        parallel?: FlowParallel.shown?(assigns.state),
        # Parallel: the editor holds the steps, the details have no pick.
        # Tests shows the test in the column (`FlowTestSidebar`), never a
        # step's own details, even with no test to show.
        selection?:
          selection_shown?(assigns.state) and not FlowParallel.shown?(assigns.state) and
            assigns.state.details_tab not in [:tests, :alerts],
        revision_panel?: revision_panel?(assigns.state),
        ctx: %{
          id: assigns.id,
          collab:
            if(not FlowParallel.shown?(assigns.state),
              do: FlowState.collab(assigns.state, assigns.target, assigns.id <> "-editing")
            ),
          called: assigns.state.called,
          script_called: assigns.state.script_called,
          outcomes: FlowState.outcomes(assigns.state),
          plain: plain_paths(assigns.state),
          context_values: FlowState.context_values(assigns.state),
          call_inputs: FlowState.call_inputs(assigns.state),
          timings: FlowTimings.build(assigns.state),
          current_user: assigns.current_user,
          diff: history_diff(assigns.state),
          match: FlowState.dry_match(assigns.state),
          # A private pipeline (`Pipelines.Private`): no request reaches it,
          # Call steps run it; its ends and gate are a call's.
          private?: FlowState.private?(assigns.state),
          call_params: call_params(assigns.state),
          link_exchange: FlowState.link_exchange(assigns.state),
          view: assigns.state.details_tab,
          # Alerts (`FlowAlerts`): each watched step's mark, and the steps lit.
          alert_marks: FlowAlerts.marks(assigns.state),
          alert_lit: FlowAlerts.lit_steps(assigns.state),
          # A preview in Executions runs this pipeline alone: its wrappers
          # show what they recorded, and say so (`FlowExecutionMode`).
          recorded_wrappers?: FlowExecutionMode.preview?(assigns.state),
          calls: FlowState.open_calls(assigns.state),
          # The steps whose callees are drawn closed, by the step's path
          # (a Script's callees share its toggle).
          closed_calls:
            for(
              key <- Map.keys(assigns.state.calls),
              not FlowState.call_open?(assigns.state, key),
              into: MapSet.new(),
              do: FlowGraph.callee_owner(key)
            ),
          edit?: assigns.state.editing?,
          # A refused save's check, by step id: the steps it names are
          # marked (`FlowEditing.save_errors/1`).
          save_errors: FlowEditing.save_errors(assigns.state),
          test_facts: FlowTestFacts.build(assigns.state),
          test_method: FlowTestFacts.method(assigns.state),
          canvas: selected_result(assigns.state),
          preview_edited?: preview_edited?(assigns.state),
          preview_method: preview_method(assigns.state),
          target: assigns.target,
          raises: raises_summary(assigns.state),
          responses: responses_summary(assigns.state),
          raises_source_attrs: raises_source_attrs(assigns.target),
          test_result: FlowTests.shown_run(assigns.state),
          # The steps' Play buttons (`FlowRuns.play_button/1`); nil when
          # the steps cannot be run.
          runs: FlowRuns.canvas(assigns.state),
          adding:
            case assigns.state.selected do
              %{kind: :add, list: list, index: index} -> {list, index}
              _other -> nil
            end
        }
      )

    ~H"""
    <div
      id={@id}
      phx-hook="FlowCanvas"
      phx-target={@target}
      data-editing={@state.editing? && "true"}
      data-flow-selected={@state.selected && @state.selected.path}
      data-orientation="horizontal"
      data-layout={if(@test_layout == :canvas, do: marked_layout(@state), else: @test_layout)}
      data-layouts-off={layouts_off(@state)}
      data-private={FlowState.private?(@state) && "true"}
      data-flow-view={@state.pipeline.id}
      data-sync-url={FlowParallel.available?(@state) && @test_layout == :canvas && @sync_url}
      data-url-orientation={@url_orientation}
      data-sync-tab={@sync_url}
      data-pipeline-tab={@state.details_tab != :configuration && @state.details_tab}
      data-time-window={
        @state.details_tab == :executions && Jason.encode!(FlowExecutions.shared_params(@state))
      }
      data-test-editing={@test_editing? && "true"}
      data-place={flow_place_ids(@state)}
      class="alternera-flow alternera-card"
    >
      <%!-- The rows above the tab's content stay at the top of what
           scrolls (`.alternera-flow-top`); the hook measures them for the
           editor's sticky headers below (`--alternera-flow-top-height`). --%>
      <%!-- The command palette's regions (`data-palette-section`): the
           rows up here, the diagram, a pick's details and the tab's list
           on the left (its own aside). --%>
      <div class="alternera-flow-top" data-flow-top data-palette-section="Flow">
        <div class="alternera-flow-header flex flex-wrap items-center gap-2 border-b border-gray-200 px-3 py-2 dark:border-gray-700">
          <%!-- What the step details and the diagram show: the steps as set,
             or what they did on the preview exchange (`FlowState.preview`,
             chosen as the editor chooses it, in the row below). --%>
          <%!-- In the Workbench's title row (`frame_presence/1`), it is here
             for fullscreen only, which shows this element and nothing around
             it. --%>
          <div
            :if={@ctx.collab}
            class={["min-w-0", @presence_in_frame? && "alternera-flow-fullscreen-only"]}
          >
            <EditingPresence.header
              id_prefix={"#{@id}#{if(@presence_in_frame?, do: "-fullscreen")}-editing"}
              participants={@ctx.collab.participants}
              me={@ctx.collab.me}
              noun="pipeline"
            />
          </div>
          <%!-- The page has it beside the pipeline's name; a Workbench tab
             has no heading of its own. --%>
          <FlowVersions.switcher :if={@host_tag} id={@id} state={@state} workbench? />
          <div id={"#{@id}-mode"} class="alternera-segmented" role="radiogroup" aria-label="Show">
            <button
              type="button"
              role="radio"
              aria-checked={to_string(@state.details_tab == :configuration)}
              phx-click="details_tab"
              phx-value-tab="configuration"
              phx-target={@target}
              class="alternera-segment px-3"
            >
              Configuration
            </button>
            <%!-- The pipeline's tests and the run of the one picked
               (`FlowTests`); not for a flow opened at an earlier revision. --%>
            <button
              type="button"
              role="radio"
              id={"#{@id}-mode-tests"}
              aria-checked={to_string(@state.details_tab == :tests)}
              phx-click="details_tab"
              phx-value-tab="tests"
              phx-target={@target}
              disabled={FlowHistory.opened_earlier?(@state) or FlowState.new?(@state)}
              title={
                if FlowState.new?(@state),
                  do: "A new pipeline has no tests until it is created",
                  else: "The pipeline's tests, and each one's run through the flow"
              }
              class="alternera-segment px-3"
            >
              Tests
              <span
                :if={(failing = FlowTests.failing(@state)) > 0}
                id={"#{@id}-mode-tests-failing"}
                class={["alternera-pill ml-1.5", TestsPanel.outcome_pill(:failed)]}
              >
                {failing} failing
              </span>
            </button>
            <%!-- The pipeline's alerts and what raises them (`FlowAlerts`,
               `AlertsHere`); not for a new pipeline, nor at an earlier
               revision: rules are not part of a revision. --%>
            <button
              type="button"
              role="radio"
              id={"#{@id}-mode-alerts"}
              aria-checked={to_string(@state.details_tab == :alerts)}
              phx-click="details_tab"
              phx-value-tab="alerts"
              phx-target={@target}
              disabled={not FlowAlerts.available?(@state)}
              title={
                cond do
                  not FlowAlerts.available?(@state) ->
                    "Not for a new pipeline, nor at an earlier revision"

                  @request_draft? ->
                    "The alert rules about the pipeline, to change in this draft"

                  true ->
                    "The pipeline's alerts, and the rules and steps that raise them"
                end
              }
              class="alternera-segment px-3"
            >
              Alerts
              <span
                :if={@state.alerts.open > 0}
                id={"#{@id}-mode-alerts-open"}
                class="alternera-pill alternera-pill-orange ml-1.5"
              >
                {@state.alerts.open} open
              </span>
              <span
                :if={(changed = length(FlowRequestDraft.alert_rules(@state))) > 0}
                id={"#{@id}-mode-alerts-changed"}
                class="alternera-pill alternera-pill-amber ml-1.5"
              >
                {changed} changed
              </span>
            </button>
            <%!-- The pipeline's newest executions (`FlowExecutions`), each
               previewed on the diagram; not for a new pipeline, nor for a
               flow opened at an earlier revision. --%>
            <button
              type="button"
              role="radio"
              id={"#{@id}-mode-executions"}
              aria-checked={to_string(@state.details_tab == :executions)}
              phx-click="details_tab"
              phx-value-tab="executions"
              phx-target={@target}
              disabled={FlowHistory.opened_earlier?(@state) or FlowState.new?(@state)}
              title={
                cond do
                  FlowState.new?(@state) -> "A new pipeline has no executions until it is created"
                  FlowHistory.opened_earlier?(@state) -> "Not at an earlier revision"
                  @request_draft? -> "The live pipeline's last executions, to run this draft on"
                  true -> "The pipeline's last executions, to preview or connect it to"
                end
              }
              class="alternera-segment px-3"
            >
              Executions
            </button>
            <%!-- The pipeline's versions (`FlowHistory`); not for a new
               pipeline. History draws earlier revisions itself, and stays
               on while it does. --%>
            <button
              :if={FlowState.history?()}
              type="button"
              role="radio"
              id={"#{@id}-mode-history"}
              aria-checked={to_string(@state.details_tab == :history)}
              phx-click="details_tab"
              phx-value-tab="history"
              phx-target={@target}
              disabled={FlowState.new?(@state)}
              title={
                cond do
                  FlowState.new?(@state) -> "A new pipeline has no history until it is created"
                  @request_draft? -> "What the draft changes, and every save of the pipeline"
                  true -> "Every save of the pipeline, to compare, restore or open as it was"
                end
              }
              class="alternera-segment px-3"
            >
              History
            </button>
          </div>
          <%!-- The Tests tab has its own in its panel. The review runs the saved
             pipeline, so not over unsaved changes. --%>
          <FlowTestsPanel.review_failures
            :if={review_failures?(@state)}
            id={"#{@id}-review-failures"}
            flow_id={@id}
            flow={@state}
          />
          <span class="flex-1"></span>
          <%!-- The browser's alone (`FlowCanvas`): orientation, zoom, fit,
             fullscreen. The layout group goes last, so it stays put when
             Parallel and Text hide the zoom buttons before it. --%>
          <div id={"#{@id}-controls"} phx-update="ignore" class="flex flex-wrap items-center gap-2">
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
              class="alternera-btn alternera-btn-outline alternera-btn-xs min-w-[3.5rem] tabular-nums"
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
              class="alternera-btn alternera-btn-secondary alternera-btn-xs"
              title="Fit to view (F)"
            >
              <.icon name="hero-arrows-pointing-in" class="w-4 h-4 mr-1" /> Fit
            </button>
            <button
              type="button"
              data-flow-action="fullscreen"
              class="alternera-btn alternera-btn-secondary alternera-btn-xs"
              title="Fullscreen"
            >
              <.icon name="hero-arrows-pointing-out" class="w-4 h-4 mr-1" />
              <span data-flow-fullscreen-label>Fullscreen</span>
            </button>
            <div class="alternera-segmented" role="radiogroup" aria-label="Orientation">
              <button
                type="button"
                role="radio"
                aria-checked="true"
                data-flow-orientation="horizontal"
                class="alternera-segment px-3"
              >
                <.icon name="hero-arrow-long-right" class="w-4 h-4 mr-1" /> Horizontal
              </button>
              <button
                type="button"
                role="radio"
                aria-checked="false"
                data-flow-orientation="vertical"
                class="alternera-segment px-3"
              >
                <.icon name="hero-arrow-long-down" class="w-4 h-4 mr-1" /> Vertical
              </button>
              <%!-- The editor's cards in place of the canvas (`FlowParallel`);
                 the server's, so it is a push. The hook marks the picked
                 one from `data-layout`. --%>
              <button
                :if={FlowParallel.available?(@state)}
                type="button"
                role="radio"
                aria-checked={to_string(marked_layout(@state) == :parallel)}
                disabled={layouts_off(@state) != nil}
                id={"#{@id}-layout-parallel"}
                data-flow-layout="parallel"
                phx-click="flow_layout"
                phx-value-layout="parallel"
                phx-target={@target}
                class="alternera-segment px-3"
                title="Side by side: in Tests the test's columns, or else the editor's cards"
              >
                <.icon name="hero-view-columns" class="w-4 h-4 mr-1" /> Parallel
              </button>
              <%!-- The editor's text (`Editor.TextMode`): the pipeline as
                 YAML, the preview beside it. --%>
              <button
                :if={FlowParallel.available?(@state)}
                type="button"
                role="radio"
                aria-checked={to_string(marked_layout(@state) == :text)}
                disabled={layouts_off(@state) != nil}
                id={"#{@id}-layout-text"}
                data-flow-layout="text"
                phx-click="flow_layout"
                phx-value-layout="text"
                phx-target={@target}
                class="alternera-segment px-3"
                title="As text (YAML): in Tests the test, or else the pipeline"
              >
                <.icon name="hero-code-bracket" class="w-4 h-4 mr-1" /> Text
              </button>
            </div>
          </div>
        </div>

        <%!-- Preview: the exchange it runs against, chosen as in the editor
           (`PreviewPanel.selector/1`). What the pipeline links and its
           last match are the Pipeline card's and its settings'. --%>
        <%!-- What the canvas draws: the exchange it previews on, and its
           switches (wrappers, called pipelines, Inline diff); nothing of
           it in Parallel, the editor's. --%>
        <div
          :if={not @parallel?}
          id={"#{@id}-preview-bar"}
          class="flex flex-wrap items-center gap-x-4 gap-y-2 border-b border-gray-200 px-3 py-2 dark:border-gray-700"
        >
          <%!-- Executions: the execution picked, as recorded or previewed
             against a revision (`FlowExecutionMode`), in place of the
             exchange selector. --%>
          <FlowExecutionsPanel.mode_bar
            :if={@state.details_tab == :executions and @state.executions != nil}
            id={@id}
            flow={@state}
            target={@target}
            current_user={@current_user}
          />
          <PreviewPanel.selector
            :if={
              @state.details_tab not in [:tests, :alerts, :history, :executions] and
                @state.preview not in [nil, :none]
            }
            dom_prefix={"#{@id}-"}
            options={FlowState.preview_options(@state)}
            selected={@state.preview_choice}
            copy_at={get_in(@state.preview, [:setup, :copy_at])}
            current_user={@current_user}
            target={@target || "##{@id}"}
          />
          <%!-- The way to what the dry run takes, wherever the selection is. --%>
          <.alternera_button
            :if={
              @state.details_tab not in [:tests, :alerts, :history] and
                @state.preview not in [nil, :none] and not FlowState.recorded_view?(@state)
            }
            id={"#{@id}-inputs-button"}
            variant="outline"
            size="xs"
            phx-click="preview_open_inputs"
            phx-target={@target || "##{@id}"}
          >
            Inputs
            <.alternera_badge
              :if={FlowInputs.edited?(@state.preview)}
              id={"#{@id}-inputs-edited"}
              color="amber"
              variant="small"
              class="ml-1"
            >
              edited
            </.alternera_badge>
          </.alternera_button>
          <%!-- A pipeline with a response cache: the dry run reads its
             entries (it never writes one); the switch runs it as if none
             were stored, Clear empties the saved pipeline's on this
             instance (`FlowState.clear_response_caches/1`). --%>
          <%= if @state.details_tab not in [:tests, :alerts, :history] and
                 @state.preview not in [nil, :none] and FlowState.response_caches?(@state) and
                 not FlowState.recorded_view?(@state) do %>
            <label
              id={"#{@id}-ignore-cache-label"}
              class="inline-flex items-center gap-2 text-sm text-gray-700 dark:text-gray-200"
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
              :if={@state.can_write? and FlowState.saved_response_caches?(@state)}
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
          <% end %>
          <span class="flex-1"></span>
          <%!-- A private pipeline: in this bar's free end, not a row of
             its own. It is never wrapped: nothing to say of wrappers. --%>
          <.private_tag :if={FlowState.private?(@state)} id={@id} callers={@state.callers} />
          <%= if @state.wrappers == [] and not FlowState.private?(@state) do %>
            <span id={"#{@id}-no-wrappers"} class="text-xs text-gray-500 dark:text-gray-400">
              No pipeline wraps this one
            </span>
          <% end %>
          <%= if @state.wrappers != [] do %>
            <label class="inline-flex items-center gap-2 text-sm text-gray-700 dark:text-gray-200">
              <.switch_button
                id={"#{@id}-wrappers"}
                checked={@state.show_wrappers?}
                phx-click="toggle_wrappers"
                phx-target={@target}
                aria-label="Show the pipelines that wrap this one"
              /> Wrappers ({length(@state.wrappers)})
            </label>
          <% end %>
          <label
            :if={@state.calls != %{}}
            class="inline-flex items-center gap-2 text-sm text-gray-700 dark:text-gray-200"
          >
            <.switch_button
              id={"#{@id}-calls"}
              checked={FlowState.all_calls_open?(@state)}
              phx-click="toggle_calls"
              phx-target={@target}
              aria-label="Show the called pipelines inside the steps that call them"
            /> Called pipelines ({map_size(@state.calls)})
          </label>
          <%!-- The selected step's result on the preview's exchange, as a
             card under its box, beside it when vertical
             (`selected_result/1`). --%>
          <label
            :if={@state.details_tab in [:configuration, :executions] and is_map(@state.preview)}
            class="inline-flex items-center gap-2 text-sm text-gray-700 dark:text-gray-200"
          >
            <.switch_button
              id={"#{@id}-results"}
              checked={@state.show_result?}
              phx-click="flow_toggle_result"
              phx-target={@target}
              aria-label="Show the selected step's result on the exchange under it"
            /> Inline diff
          </label>
          <.send_through id={@id} state={@state} target={@target} current_user={@current_user} />
          <%!-- The picked execution's request, else the chooser of the
             pipelines list (`FlowExecutions.replay/3`). --%>
          <span
            :if={FlowExecutions.replay_offered?(@state)}
            class="relative inline-flex ml-auto"
          >
            <.alternera_button
              id={"#{@id}-send-request"}
              size="sm"
              variant="secondary"
              phx-click="flow_execution_replay"
              phx-target={@target}
            >
              <.icon name="hero-paper-airplane" class="w-4 h-4 mr-1" /> Send request
            </.alternera_button>
            <ReplayPicker.popover
              :if={FlowExecutions.replay_picker(@state)}
              id={"#{@id}-replay-picker"}
              picker={FlowExecutions.replay_picker(@state)}
              current_user={@current_user}
              target={@target}
            />
          </span>
        </div>

        <%!-- Parallel has no preview bar: there the private tag is a
           band of its own. --%>
        <div
          :if={@parallel? and FlowState.private?(@state)}
          class="alternera-flow-private-band"
        >
          <.private_tag id={@id} callers={@state.callers} />
          <.send_through id={@id} state={@state} target={@target} current_user={@current_user} />
        </div>

        <%!-- Parallel has the editor's bar; Executions in Parallel still
           reports its Connect here. --%>
        <%!-- The preview's exchange went through another revision than
           the one drawn: its recorded calls are those of that revision's
           steps (`FlowState.preview_revision_gap/1`). --%>
        <.revision_gap_note
          :if={
            not @parallel? and @state.details_tab not in [:tests, :alerts, :history] and
              not FlowState.recorded_view?(@state)
          }
          id={@id}
          gap={FlowState.preview_revision_gap(@state)}
        />
        <%!-- As recorded on a revision no version holds, or none at all:
           the current pipeline carries the recorded outcomes
           (`FlowExecutionMode.gap/1`). --%>
        <.recorded_gap_note
          :if={not @parallel?}
          id={@id}
          gap={FlowExecutionMode.gap(@state)}
        />

        <.edit_bar
          :if={not @parallel? or @state.details_tab == :executions}
          id={@id}
          state={@state}
          target={@target}
          current_user={@current_user}
        />

        <div
          :if={@state.unseen_draft? and not @state.editing? and not @parallel?}
          id={"#{@id}-unseen-draft"}
          class="flex flex-wrap items-center gap-2 border-b border-gray-200 border-l-4 border-l-amber-500 bg-white px-3 py-1.5 text-xs text-gray-700 dark:border-gray-700 dark:bg-gray-900/60 dark:text-gray-200"
        >
          <span class="flex-1">
            {if @request_draft?,
              do:
                "This draft has unsaved changes, not drawn here: the flow and its tests show the draft as it was saved.",
              else:
                "This pipeline has a draft with unsaved changes, not drawn here: the flow and its tests show the saved pipeline."}
          </span>
          <button
            :if={
              FlowEditing.can_edit?(@state) and
                @state.details_tab not in [:history, :executions, :tests, :alerts]
            }
            type="button"
            id={"#{@id}-unseen-draft-edit"}
            phx-click="flow_edit"
            phx-target={@target}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs"
          >
            Edit the draft
          </button>
        </div>
        <div
          :if={@state.draft != nil and @state.draft.dirty? and not @state.editing? and not @parallel?}
          id={"#{@id}-draft"}
          class="border-b border-gray-200 bg-white px-3 py-1.5 text-xs text-gray-600 dark:border-gray-700 dark:bg-gray-800 dark:text-gray-300"
        >
          <.icon
            name="hero-pencil-square"
            class="w-3.5 h-3.5 mr-1 text-amber-600 dark:text-amber-400"
          /> Showing your open draft, with its unsaved changes. Save it on Configuration.
        </div>
        <FlowHistoryPanel.removed_bar :if={@state.details_tab == :history} id={@id} flow={@state} />
        <%!-- The tab's list on the left, the canvas (or, in Parallel, the
           editor) beside it, and a pick's details on the right. --%>
        <FlowTestSidebar.bar
          :if={@test_editing?}
          id={@id}
          flow={@state}
          target={@target}
          dom_prefix={@dom_prefix}
        />
      </div>
      <div class="alternera-flow-main">
        <div class={[
          "alternera-flow-body",
          (@parallel? and @state.details_tab == :configuration) && "hidden"
        ]}>
          <%!-- History (`FlowHistory`): the versions left of the diagram,
             and the comparison as text in its place (the canvas stays,
             hidden, for its hook). --%>
          <FlowHistoryPanel.sidebar
            :if={@state.details_tab == :history and @state.history}
            id={@id}
            flow={@state}
            target={@target}
            current_user={@current_user}
          />
          <%!-- Executions (`FlowExecutions`): the executions left of the
             diagram, the one picked previewed on it. --%>
          <FlowExecutionsPanel.sidebar
            :if={@state.details_tab == :executions and @state.executions != nil}
            id={@id}
            flow={@state}
            target={@target}
            current_user={@current_user}
          />
          <%!-- Tests (`FlowTests`): the tests left of the diagram, a test's
             run drawn on it, its panel on the right, a step's details
             beside that on a tab of their own. --%>
          <FlowTestsPanel.panel
            :if={@state.details_tab == :tests}
            id={@id}
            flow={@state}
            target={@target}
            current_user={@current_user}
          />
          <%!-- Alerts (`FlowAlerts`): the pipeline's alerts and the rules
             about it left of the diagram, a mark on each step watched. --%>
          <.live_component
            :if={@state.details_tab == :alerts}
            module={AlertsHere}
            id={"#{@id}-alerts"}
            thing={%{kind: :pipeline, id: to_string(@state.pipeline.id), name: @state.pipeline.name}}
            pipeline={@state.pipeline}
            tenant_id={@state.tenant_id}
            current_user={@current_user}
            host={@target}
            host_lit={@state.alerts.lit}
            pick={@state.alerts.pick}
            gen={@state.alerts.gen}
            request_draft={FlowRequestDraft.row(@state)}
            can_write={FlowEditing.can_edit?(@state) and FlowRequestDraft.open?(@state)}
          />
          <.resize_handle />
          <FlowHistoryPanel.text_diff
            :if={history_text?(@state) and not @parallel?}
            id={@id}
            flow={@state}
          />
          <div
            class={[
              "alternera-flow-viewport",
              (history_text?(@state) or @parallel? or @test_layout != :canvas) && "hidden"
            ]}
            data-flow-viewport
            data-palette-section="Steps"
            tabindex="0"
            aria-label="Pipeline flow. Drag to pan, Ctrl or Cmd and the wheel to zoom."
          >
            <div class="alternera-flow-world" data-flow-world>
              <%!-- The pipeline's card, and under it what is around it:
                   Called by (a private pipeline) or Wrapped by, then Calls.
                   Its triggers, the API definitions and its possible
                   responses are in the Pipeline panel the card opens
                   (`FlowPipelinePanel`). --%>
              <div class="alternera-flow-sheets-row">
                <div class="alternera-flow-sheets">
                  <.pipeline_box
                    pipeline={@state.drawn_from}
                    linked={FlowState.linked_exchange_id(@state)}
                    api_coverage={
                      if(not @ctx.private?,
                        do: AccessTable.coverage(@state.tenant_id, access_subject(@state.drawn_from))
                      )
                    }
                    ctx={@ctx}
                  />
                  <.called_by :if={@ctx.private?} id={@id} callers={@state.callers} flow={@state} />
                  <.wrapped_by
                    :if={wrappers_offered?(@state)}
                    id={@id}
                    wrappers={@state.wrappers}
                    flow={@state}
                    target={@target}
                  />
                  <.calls_box
                    :if={calls_offered?(@state)}
                    id={@id}
                    calls={top_calls(@state)}
                    flow={@state}
                    target={@target}
                  />
                </div>
              </div>
              <%= if @frames == [] do %>
                <div class="alternera-flow-seq alternera-flow-main" style={pair_room(@pair_lines)}>
                  <.terminal side="request" ctx={@ctx} />
                  <div class="alternera-flow-arrow" aria-hidden="true"></div>
                  <%= if @ctx.private? do %>
                    <.parameters_box pipeline={@state.drawn_from} ctx={@ctx} />
                  <% else %>
                    <.match_box pipeline={@state.drawn_from} ctx={@ctx} />
                  <% end %>
                  <%= for section <- @state.flow.sections do %>
                    <div class="alternera-flow-arrow" aria-hidden="true"></div>
                    <.flow_section
                      section={section}
                      inner={[]}
                      ctx={@ctx}
                    />
                  <% end %>
                  <div class="alternera-flow-arrow" aria-hidden="true"></div>
                  <.terminal side="response" ctx={@ctx} />
                </div>
                <.flow_section
                  section={@state.flow.on_error}
                  raises={@ctx.raises}
                  inner={[]}
                  ctx={@ctx}
                />
              <% else %>
                <div class="alternera-flow-seq alternera-flow-main">
                  <.terminal side="request" ctx={@ctx} />
                  <div class="alternera-flow-arrow" aria-hidden="true"></div>
                  <.flow_frame frame={hd(@frames)} inner={tl(@frames)} ctx={@ctx} />
                  <div class="alternera-flow-arrow" aria-hidden="true"></div>
                  <.terminal side="response" ctx={@ctx} />
                </div>
              <% end %>
              <.pair_lines id={@ctx.id} lines={@pair_lines} />
            </div>
          </div>
          <.resize_handle edge="details" />
          <%!-- History with something picked: the revision's panel and the
             pick's details share the column, one tab each
             (`FlowHistory.show_panel/2`). Without tabs the wrapper is
             `display: contents`, out of the layout. --%>
          <div
            class={if(@tabbed?, do: "alternera-flow-details-tabbed", else: "contents")}
            data-palette-section="Details"
          >
            <.alternera_tabs
              :if={execution_tabs?(@state)}
              id={"#{@id}-execution-tabs"}
              active={to_string(@state.executions.panel)}
              on_change="flow_execution_panel"
              target={@target}
              size="sm"
              nav_label="Execution or selection"
              class="px-3"
            >
              <:tab id="execution" label="Execution" />
              <:tab id="selection" label={selection_label(@state.selected)} />
            </.alternera_tabs>
            <.alternera_tabs
              :if={history_tabs?(@state)}
              id={"#{@id}-history-tabs"}
              active={to_string(@state.history.panel)}
              on_change="flow_history_panel"
              target={@target}
              size="sm"
              nav_label="Revision or selection"
              class="px-3"
            >
              <:tab id="revision" label={FlowHistoryPanel.revision_label(@state)} />
              <:tab id="selection" label={selection_label(@state.selected)} />
            </.alternera_tabs>
            <%!-- Configuration with a step picked: its details and the
               pipeline's, a tab each. --%>
            <.alternera_tabs
              :if={FlowState.pipeline_tabs?(@state)}
              id={"#{@id}-pipeline-tabs"}
              active={if(FlowState.pipeline_tab?(@state), do: "pipeline", else: "selection")}
              on_change="flow_pipeline_panel"
              target={@target}
              size="sm"
              nav_label="Pipeline or selection"
              class="px-3"
            >
              <:tab id="pipeline" label="Pipeline" />
              <:tab id="selection" label={selection_label(@state.selected)} />
            </.alternera_tabs>
            <%!-- Tests with a part of the test picked: that part and the
               test's own (its last run and timings), a tab each. --%>
            <.alternera_tabs
              :if={FlowTests.tabs?(@state)}
              id={"#{@id}-test-tabs"}
              active={if(FlowTests.test_tab?(@state), do: "test", else: "selection")}
              on_change="flow_test_panel"
              target={@target}
              size="sm"
              nav_label="Test or selection"
              class="px-3"
            >
              <:tab id="test" label="Test" />
              <:tab id="selection" label={test_selection_label(@state)} />
            </.alternera_tabs>
            <.terminal_details
              :if={@selection? && @state.selected.kind == :terminal}
              id={@id}
              flow={@state}
              target={@target}
              current_user={@current_user}
            />
            <FlowMatchPanel.panel
              :if={@selection? && @state.selected.kind == :match}
              collab={@ctx.collab}
              id={@id}
              flow={@state}
              target={@target}
              current_user={@current_user}
            />
            <FlowPipelinePanel.panel
              :if={
                (@selection? && @state.selected.kind == :pipeline) or
                  FlowState.pipeline_tab?(@state)
              }
              collab={@ctx.collab}
              id={@id}
              flow={@state}
              target={@target}
              current_user={@current_user}
              responses={@ctx.responses}
              raises_source_attrs={@ctx.raises_source_attrs}
              api?={api_section?(@state, @ctx, @parallel?)}
            />
            <FlowAddPanel.panel
              :if={@selection? && @state.selected.kind == :add}
              id={@id}
              flow={@state}
              target={@target}
            />
            <FlowHistoryPanel.panel
              :if={@revision_panel?}
              id={@id}
              flow={@state}
              target={@target}
              current_user={@current_user}
            />
            <FlowExecutionsPanel.panel
              :if={@state.details_tab == :executions and @state.executions != nil and not @selection?}
              id={@id}
              flow={@state}
              target={@target}
              current_user={@current_user}
            />
            <FlowTestSidebar.sidebar
              :if={@test_sidebar?}
              id={@id}
              flow={@state}
              target={@target}
              current_user={@current_user}
              host_tag={@host_tag}
              dom_prefix={@dom_prefix}
            />
            <.node_details
              :if={@selection? && @state.selected.kind not in [:terminal, :pipeline, :add, :match]}
              id={@id}
              node={@state.selected}
              called={@state.called}
              script_called={@state.script_called}
              target={@target}
              pipeline_id={to_string(@state.pipeline.id)}
              flow={@state}
              current_user={@current_user}
              collab={@ctx.collab}
            />
          </div>
        </div>
        <%!-- Parallel: the editor's cards, under the tab's list (Tests,
           History) and in place of the canvas. --%>
        <%!-- In Parallel, the comparison as text takes the editor's place
           (both its columns); the editor stays, hidden, with its state. --%>
        <%!-- The test as text or in columns (`FlowTestEditing.layout/1`), in
           the same place. --%>
        <div :if={@test_layout != :canvas} class="min-w-0 flex-1">
          <FlowTestSidebar.sidebar
            id={@id}
            flow={@state}
            target={@target}
            current_user={@current_user}
            host_tag={@host_tag}
            dom_prefix={@dom_prefix}
          />
        </div>
        <div :if={@parallel? and history_text?(@state)} class="alternera-flow-parallel">
          <FlowHistoryPanel.text_diff id={@id} flow={@state} />
        </div>
        <div
          :if={@editor?}
          class={["min-w-0 flex-1", (history_text?(@state) or not @parallel?) && "hidden"]}
        >
          <.live_component
            module={AlterneraWeb.PipelinesLive.FlowParallelEditor}
            id={"#{@id}-parallel"}
            flow={@state}
            flow_id={@id}
            target={@target}
            current_user={@current_user}
            host_tag={@host_tag}
            dom_prefix={@dom_prefix}
            presence_in_frame?={@presence_in_frame?}
          />
        </div>
      </div>
      <.live_component
        :if={FlowRequestDraft.drawn?(@state) and FlowEditing.can_edit?(@state)}
        module={DraftUpToDate}
        id={"#{@id}-update"}
        draft={FlowRequestDraft.row(@state)}
        name={@state.pipeline.name}
        current_user={@current_user}
      />
      <RenameWizard.wizard
        :if={@state.rename_wizard}
        id={"#{@id}-rename-wizard"}
        wizard={@state.rename_wizard}
        target={@target}
      />
    </div>
    """
  end

  # The pipeline's own settings as a card above the flow: a click opens
  # them in the details (`FlowPipelinePanel`).
  @doc """
  The drag handle on a side panel's inner edge, `FlowCanvas`'s; CSS shows it
  only beside a panel. `edge` is the panel it sizes: "list" the one before
  it, "details" the one after it, "form" the test editor's form after the
  canvas.
  """
  attr :edge, :string, default: "list"

  # A focusable separator needs a value: these are placeholders until
  # `FlowCanvas` mounts and sets them to the panel's width in pixels.
  def resize_handle(assigns) do
    ~H"""
    <div
      class="alternera-flow-resize"
      data-flow-resize={@edge}
      role="separator"
      aria-orientation="vertical"
      aria-label="Resize the side panel"
      aria-valuemin="0"
      aria-valuemax="100"
      aria-valuenow="50"
      title="Drag to resize, double-click for the default width"
      tabindex="0"
    >
    </div>
    """
  end

  attr :pipeline, :map, required: true, doc: "the pipeline as drawn (`drawn_from`)"

  attr :linked, :string,
    default: nil,
    doc: "the exchange it links (`FlowState.linked_exchange_id/1`)"

  attr :api_coverage, :any,
    default: nil,
    doc: "an API that checks access and covers the pipeline (`AccessTable.coverage/2`)"

  attr :ctx, :map, required: true

  defp pipeline_box(assigns) do
    labels = (field(assigns.pipeline, :labels) || %{}) |> Enum.sort_by(&elem(&1, 0))

    assigns =
      assign(assigns,
        name:
          case field(assigns.pipeline, :name) do
            name when name in [nil, ""] -> "New pipeline"
            name -> name
          end,
        enabled?: field(assigns.pipeline, :enabled) != false,
        priority: field(assigns.pipeline, :priority),
        deadline: field(assigns.pipeline, :deadline_ms),
        labels: Enum.take(labels, 3),
        more_labels: max(length(labels) - 3, 0),
        parameters: declared(Declarations.names(field(assigns.pipeline, :parameters))),
        context: declared(ContextDeclarations.names(field(assigns.pipeline, :context)))
      )

    ~H"""
    <%!-- A settings sheet, not a step: a filled band naming the pipeline
         over its settings as rows (`alternera-flow-sheet`). --%>
    <button
      type="button"
      id={"#{@ctx.id}-node-pipeline"}
      data-flow-node="pipeline"
      class={["alternera-flow-sheet", EditingPresence.node_accent(@ctx.collab, "meta")]}
      title="The pipeline's own settings"
    >
      <EditingPresence.node_badges
        id={"#{@ctx.id}-node-pipeline-editing"}
        node="meta"
        collab={@ctx.collab}
      />
      <span class="alternera-flow-sheet-band">
        <span class="alternera-flow-sheet-kind">
          <.icon name="hero-cog-6-tooth" class="h-3 w-3" /> Pipeline
          <span :if={@ctx.private?}>· Private</span>
          <.api_shield
            :if={@api_coverage}
            id={"#{@ctx.id}-pipeline-api-shield"}
            coverage={@api_coverage}
          />
        </span>
        <span class="alternera-flow-sheet-name">{@name}</span>
        <FlowHistoryPanel.diff_badge
          :if={@ctx.diff && @ctx.diff.meta != []}
          mark={:changed}
          id={"#{@ctx.id}-node-pipeline-diff"}
          title={"Changed: " <> Enum.map_join(@ctx.diff.meta, ", ", &to_string/1)}
        />
      </span>
      <span class="alternera-flow-sheet-body">
        <span class="flex flex-wrap items-center gap-x-3 gap-y-1">
          <span class={[
            "alternera-pill",
            if(@enabled?, do: "alternera-pill-sky", else: "alternera-pill-gray")
          ]}>
            {if @enabled?, do: "Enabled", else: "Disabled"}
          </span>
          <%!-- Priority orders matching; a private pipeline matches nothing. --%>
          <span :if={@priority && not @ctx.private?}>
            <span class="alternera-flow-sheet-label">Priority</span> {@priority}
          </span>
          <span :if={@deadline}>
            <span class="alternera-flow-sheet-label">Deadline</span> {@deadline} ms
          </span>
        </span>
        <span id={"#{@ctx.id}-pipeline-linked"} class="block" title={@linked}>
          <span class="alternera-flow-sheet-label">Connected exchange</span>
          <span class="font-mono">{if @linked, do: String.slice(@linked, 0, 8), else: "none"}</span>
        </span>
        <span :if={@labels != []} class="flex flex-wrap gap-1">
          <span :for={{key, value} <- @labels} class="alternera-pill alternera-pill-gray font-mono">
            {key}{if value not in [nil, ""], do: "=" <> to_string(value)}
          </span>
          <span :if={@more_labels > 0} class="alternera-flow-sheet-label">+{@more_labels}</span>
        </span>
        <.declared_row
          id={"#{@ctx.id}-pipeline-card-parameters"}
          label="Parameters"
          names={@parameters}
        />
        <.declared_row id={"#{@ctx.id}-pipeline-card-context"} label="Context" names={@context} />
      </span>
    </button>
    """
  end

  attr :id, :string, required: true
  attr :coverage, :any, required: true

  # The Pipeline card's mark for an API that checks access ahead of it
  # (`AccessFields.api_note/1` says the same in the Pipeline panel): a
  # sky shield when the API decides every request the pipeline takes, a
  # grey one when its own block still decides some (an open operation, a
  # change not released yet, or a pipeline the API covers in part); the
  # API named in words either way.
  defp api_shield(%{coverage: {kind, entry}} = assigns) do
    whole? = AccessFields.covered_whole?(assigns.coverage)

    {state, title} =
      cond do
        whole? ->
          {"all", "Covered by the API #{entry.name}: it decides who may run this pipeline"}

        kind == :all and not Map.get(entry, :live?, true) ->
          {"pending",
           "Covered by the API #{entry.name} once the releases in force hold its access; until then " <>
             "this pipeline's own block decides"}

        kind == :all ->
          {"open",
           "Covered by the API #{entry.name}, which checks every request first; its open " <>
             "operations still meet this pipeline's own block"}

        true ->
          {"some",
           "Partly covered by the API #{entry.name}: it decides some of the requests this " <>
             "pipeline takes; its own block decides the rest"}
      end

    assigns =
      assign(assigns,
        name: entry.name,
        whole?: whole?,
        state: state,
        title: title,
        suffix: if(kind == :some, do: " (partly)", else: "")
      )

    ~H"""
    <span
      id={@id}
      data-api-shield={@state}
      title={@title}
      class={[
        "ml-1 inline-flex min-w-0 items-center gap-0.5 normal-case tracking-normal",
        if(@whole?,
          do: "text-sky-700 dark:text-sky-300",
          else: "text-gray-600 dark:text-gray-300"
        )
      ]}
    >
      · <.icon name="hero-shield-check" class="h-3.5 w-3.5 shrink-0" />
      <span class="max-w-[12rem] truncate">
        <span class="sr-only">{@title}.</span>
        <span aria-hidden="true">API {@name}{@suffix}</span>
      </span>
    </span>
    """
  end

  # The pipeline as `AccessTable.coverage/2` reads it: its host and path.
  defp access_subject(pipeline),
    do: %{host_pattern: field(pipeline, :host_pattern), conditions: field(pipeline, :conditions)}

  # The names as a row shows them: a row of a draft may have none yet, or
  # one a second row repeats until the save refuses it.
  defp declared(names), do: names |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq()

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :names, :list, required: true

  # A row of the Pipeline card naming what is declared; none when nothing is.
  defp declared_row(assigns) do
    assigns = assign(assigns, shown: Enum.take(assigns.names, 3), more: length(assigns.names) - 3)

    ~H"""
    <span
      :if={@names != []}
      id={@id}
      class="flex flex-wrap items-center gap-1"
      title={Enum.join(@names, ", ")}
    >
      <span class="alternera-flow-sheet-label">{@label}</span>
      <span
        :for={name <- @shown}
        id={"#{@id}-#{name}"}
        class="alternera-pill alternera-pill-gray alternera-flow-name-pill font-mono"
      >
        {name}
      </span>
      <span :if={@more > 0} id={"#{@id}-more"} class="alternera-flow-sheet-label">+{@more}</span>
    </span>
    """
  end

  # The preview runs on something typed in (`FlowInputs`): said on the
  # Request end, which in Tests and History is not the preview's.
  defp preview_edited?(%{details_tab: tab}) when tab in [:tests, :alerts, :history], do: false
  defp preview_edited?(state), do: FlowInputs.edited?(state.preview)

  defp preview_method(%{details_tab: tab}) when tab in [:tests, :alerts, :history], do: nil
  defp preview_method(state), do: FlowRequest.method(state.preview)

  # The ends' names: a request and its response, or for a private
  # pipeline a call into it and what it returns.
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
    <span :if={@flows != []} id={"#{@id}-through"} class="relative inline-flex ml-auto min-w-0">
      <%= case @flows do %>
        <% [flow] -> %>
          <.alternera_button
            id={"#{@id}-send-through"}
            size="sm"
            variant="secondary"
            class="min-w-0"
            phx-click="flow_send_through"
            phx-value-pipeline={flow.id}
            phx-target={@target}
          >
            <.icon name="hero-paper-airplane" class="w-4 h-4 mr-1 shrink-0" />
            <span class="max-w-xs truncate" title={flow.name}>
              Send through {PipelineNames.beside(flow.name, @state.pipeline.name)}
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

  defp terminal_name("request", true), do: "Call in"
  defp terminal_name("response", true), do: "Return"
  defp terminal_name("request", _private?), do: "Request"
  defp terminal_name(_response, _private?), do: "Response"

  defp params_label(nil), do: "no parameters"
  defp params_label(%{declared: []}), do: "no parameters"
  defp params_label(%{declared: [_one]}), do: "1 parameter"
  defp params_label(%{declared: declared}), do: "#{length(declared)} parameters"

  @doc """
  A private pipeline's parameters (`Pipelines.Private`): what it declares
  (name, type, required, default, description) and, on the preview's call,
  what the preview's call passes (`passed`, as text, masked, and
  `passed_from`: `:edited`, `:recorded` or `:default`;
  `FlowInputs.parameter_rows_by_name/1`), as `%{declared: [...]}`; nil
  for any other pipeline. The Parameters box draws it, and the panel it
  opens (`FlowMatchPanel`) lists it.
  """
  @spec call_params(map()) :: %{declared: [map()]} | nil
  def call_params(state) do
    if FlowState.private?(state) do
      passed = FlowInputs.parameter_rows_by_name(state)

      declared =
        for row <- List.wrap(field(state.drawn_from, :parameters)),
            name = row["name"] || Map.get(row, :name),
            is_binary(name) do
          %{
            name: name,
            type: row["type"] || Map.get(row, :type) || "text",
            required?: (row["required"] || Map.get(row, :required)) == true,
            default: default_text(row),
            description: blank_to_nil(row["description"] || Map.get(row, :description)),
            passed: passed |> Map.get(name) |> passed_text(),
            passed_from: passed |> Map.get(name) |> passed_from()
          }
        end

      %{declared: declared}
    end
  end

  defp passed_text(%{text: text}) when is_binary(text) and text != "", do: text
  defp passed_text(_row), do: nil

  defp passed_from(%{edited?: true}), do: :edited
  defp passed_from(%{source: source}) when source in [:recorded, :default], do: source
  defp passed_from(_row), do: nil

  # A declared default as text (a JSON value as JSON); nil without one.
  defp default_text(row) do
    case Map.get(row, "default", Map.get(row, :default)) do
      nil -> nil
      value -> PreviewInputs.text(value)
    end
  end

  defp blank_to_nil(text) when is_binary(text),
    do: if(String.trim(text) == "", do: nil, else: text)

  defp blank_to_nil(_other), do: nil

  # In place of the Match box for a private pipeline, which no request
  # matches: what a call passes it. A click opens the match's panel, where
  # its host stays `[private]` (`FlowMatchPanel`).
  attr :pipeline, :map, required: true
  attr :ctx, :map, required: true

  defp parameters_box(assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@ctx.id}-node-match"}
      data-flow-node="match"
      class="alternera-flow-node alternera-flow-params"
      title="What a Call step passes this pipeline"
    >
      <span :if={@ctx.match} class="inline-flex items-center gap-1.5 self-start">
        <.alternera_badge color="indigo">called</.alternera_badge>
        <.node_time us={@ctx.match.us} label={Map.get(@ctx.match, :us_label)} />
      </span>
      <span class="flex items-center gap-1.5">
        <.icon
          name="hero-arrow-down-on-square"
          class="h-3.5 w-3.5 flex-none text-gray-500 dark:text-gray-400"
        />
        <span class="alternera-flow-node-name">Parameters</span>
      </span>
      <span :if={@ctx.call_params.declared == []} class="alternera-flow-node-summary">
        none declared
      </span>
      <span
        :for={param <- @ctx.call_params.declared}
        id={"#{@ctx.id}-param-#{param.name}"}
        class="alternera-flow-node-summary block"
      >
        <span class="font-mono text-gray-800 dark:text-gray-100">{param.name}</span>
        {param.type}{if param.required?, do: " · required"}
        <span :if={param.passed} class="block truncate font-mono" title={param.passed}>
          = {param.passed}
        </span>
      </span>
    </button>
    """
  end

  # A private pipeline's callers, under its card: each a link to its flow,
  # previewing the same exchange.
  attr :id, :string, required: true
  attr :callers, :list, required: true
  attr :flow, :map, required: true

  defp called_by(assigns) do
    ~H"""
    <div id={"#{@id}-called-by"} class="alternera-flow-called-by">
      <span class="alternera-flow-sheet-label">Called by</span>
      <ClampBox.clamp_box id={"#{@id}-called-by-rows"} label="Called by">
        <span :if={@callers == []} class="text-gray-500 dark:text-gray-400">
          no pipeline: a Call step or a Script's pipeline.call names it by id or name
        </span>
        <.link
          :for={caller <- @callers}
          id={"#{@id}-called-by-#{caller.id}"}
          navigate={flow_path(caller.id, FlowState.link_exchange(@flow), @flow.details_tab)}
          data-workbench-open={
            workbench_key(caller.id, FlowState.link_exchange(@flow), @flow.details_tab)
          }
          class="block truncate text-blue-600 hover:underline dark:text-blue-400"
        >
          ↳ {caller.name}
        </.link>
      </ClampBox.clamp_box>
    </div>
    """
  end

  # The pipelines that wrap this one, under its card as a private
  # pipeline's callers are: each a link to its flow, previewing the same
  # exchange, with the inner parameters it takes (what an Outer pipeline
  # parameter target here may write), and the switch's action to draw them
  # around the flow.
  attr :id, :string, required: true
  attr :wrappers, :list, required: true
  attr :flow, :map, required: true
  attr :target, :any, default: nil

  defp wrapped_by(assigns) do
    ~H"""
    <div id={"#{@id}-wrapped-by"} class="alternera-flow-called-by">
      <span class="alternera-flow-sheet-label">Wrapped by</span>
      <ClampBox.clamp_box id={"#{@id}-wrapped-by-rows"} label="Wrapped by">
        <div
          :for={wrapper <- @wrappers}
          id={"#{@id}-wrapped-by-#{wrapper.pipeline.id}"}
          data-palette-scope={wrapper.pipeline.name}
        >
          <div class="flex items-center gap-2">
            <.link
              navigate={
                flow_path(wrapper.pipeline.id, FlowState.link_exchange(@flow), @flow.details_tab)
              }
              data-workbench-open={
                workbench_key(wrapper.pipeline.id, FlowState.link_exchange(@flow), @flow.details_tab)
              }
              class="min-w-0 flex-1 truncate text-blue-600 hover:underline dark:text-blue-400"
            >
              ↰ {wrapper.pipeline.name}
            </.link>
            <span
              :if={FlowState.wrapper_shown?(@flow, to_string(wrapper.pipeline.id))}
              class="shrink-0 text-gray-500 dark:text-gray-400"
            >
              on the canvas
            </span>
            <button
              :if={not FlowState.wrapper_shown?(@flow, to_string(wrapper.pipeline.id))}
              type="button"
              id={"#{@id}-wrapped-by-#{wrapper.pipeline.id}-show"}
              phx-click="show_wrapper"
              phx-value-id={wrapper.pipeline.id}
              phx-target={@target}
              title="Draw this pipeline around the flow (its name opens its own flow)"
              class="alternera-btn alternera-btn-secondary alternera-btn-xs shrink-0"
            >
              Show around
            </button>
          </div>
          <span
            :if={inner_names(wrapper) != []}
            class="block truncate pl-4 text-gray-500 dark:text-gray-400"
          >
            takes <span class="font-mono">{Enum.join(inner_names(wrapper), ", ")}</span>
          </span>
        </div>
      </ClampBox.clamp_box>
    </div>
    """
  end

  # The pipelines this one's own steps call (not those a callee calls in
  # turn): a Call step's, and each `pipeline.call` of a Script, in the
  # flow's order, each a link to its flow and Show inline, which draws it inside
  # its step (`FlowState.toggle_call/2`), as Wrapped by
  # does for the wrappers.
  attr :id, :string, required: true
  attr :calls, :list, required: true
  attr :flow, :map, required: true
  attr :target, :any, default: nil

  defp calls_box(assigns) do
    ~H"""
    <div id={"#{@id}-calls-box"} class="alternera-flow-called-by">
      <span class="alternera-flow-sheet-label">Calls</span>
      <ClampBox.clamp_box id={"#{@id}-calls-box-rows"} label="Calls">
        <div :for={call <- @calls} id={"#{@id}-calls-box-#{call.dom}"} class="flex items-center gap-2">
          <.link
            navigate={flow_path(call.pipeline.id, FlowState.link_exchange(@flow), @flow.details_tab)}
            data-workbench-open={
              workbench_key(call.pipeline.id, FlowState.link_exchange(@flow), @flow.details_tab)
            }
            class="min-w-0 flex-1 truncate text-blue-600 hover:underline dark:text-blue-400"
            title={"Called from step #{call.step}"}
          >
            ↳ {call.pipeline.name}
          </.link>
          <span :if={call.open?} class="shrink-0 text-gray-500 dark:text-gray-400">
            on the canvas
          </span>
          <button
            :if={not call.open?}
            type="button"
            id={"#{@id}-calls-box-#{call.dom}-show"}
            phx-click="toggle_call"
            phx-value-path={call.owner}
            phx-target={@target}
            title="Draw this pipeline inline, inside the step that calls it"
            class="alternera-btn alternera-btn-secondary alternera-btn-xs shrink-0"
          >
            Show inline
          </button>
        </div>
      </ClampBox.clamp_box>
    </div>
    """
  end

  # Whether the Calls box has a call to offer: one not drawn yet.
  defp calls_offered?(state), do: Enum.any?(top_calls(state), &(not &1.open?))

  # Whether the canvas draws the API section: a saved pipeline as it is
  # now (not an earlier revision), one requests reach (not private).
  defp api_section?(state, ctx, parallel?),
    do:
      not parallel? and not ctx.private? and not FlowState.new?(state) and
        not FlowRequestDraft.draft?(state) and
        not FlowState.historical?(state)

  # Whether Wrapped by has a wrapper to offer: one not drawn yet.
  defp wrappers_offered?(state),
    do:
      Enum.any?(state.wrappers, &(not FlowState.wrapper_shown?(state, to_string(&1.pipeline.id))))

  # One row per step of the pipeline itself that calls (a Script calling
  # several pipelines is one row each), in path order.
  defp top_calls(state) do
    for {key, frame} <- Enum.sort_by(state.calls, &elem(&1, 0)),
        owner = FlowGraph.callee_owner(key),
        match?({nil, _local}, FlowState.split_scope(owner)) do
      %{
        pipeline: frame.pipeline,
        owner: owner,
        step: step_name(state.flow, owner),
        dom: String.replace(key, ~r/[^A-Za-z0-9_-]/, "-"),
        open?: FlowState.call_open?(state, key)
      }
    end
  end

  defp step_name(flow, path) do
    Enum.find_value(FlowGraph.all_nodes(flow), path, fn node ->
      if Map.get(node, :path) == path, do: Map.get(node, :id) || path
    end)
  end

  defp inner_names(%{pipeline: pipeline}),
    do: pipeline |> Nesting.inner_parameters() |> Declarations.names()

  # While editing, an empty host field is a host still to be typed, which
  # the save check refuses; it is any host only in a pipeline already stored.
  defp match_host(host, true) when host in [nil, ""], do: "no host yet"
  defp match_host(host, _edit?), do: HostPatternField.display(host)

  # The pipeline's match, the gate a request passes before Before: its
  # host and conditions. A click opens them (`FlowMatchPanel`).
  attr :pipeline, :map, required: true
  attr :ctx, :map, required: true

  defp match_box(assigns) do
    conditions = List.wrap(field(assigns.pipeline, :conditions))

    assigns =
      assign(assigns,
        host_text: match_host(field(assigns.pipeline, :host_pattern), assigns.ctx.edit?),
        private?: field(assigns.pipeline, :private) == true,
        conditions: conditions,
        summary: FlowGraph.conditions_text(conditions, 24)
      )

    ~H"""
    <button
      type="button"
      id={"#{@ctx.id}-node-match"}
      data-flow-node="match"
      class={[
        "alternera-flow-node alternera-flow-match",
        EditingPresence.node_accent(@ctx.collab, "match")
      ]}
      title={"Host: #{@host_text}. " <> FlowGraph.conditions_text(@conditions, :infinity)}
    >
      <EditingPresence.node_badges
        id={"#{@ctx.id}-node-match-editing"}
        node="match"
        collab={@ctx.collab}
      />
      <span
        :if={@ctx.match}
        id={"#{@ctx.id}-node-match-result"}
        class="inline-flex items-center gap-1.5 self-start"
      >
        <.match_pill matched?={@ctx.match.matched?} />
        <.node_time us={@ctx.match.us} label={Map.get(@ctx.match, :us_label)} />
      </span>
      <FlowHistoryPanel.diff_badge
        :if={@ctx.diff && @ctx.diff.match?}
        mark={:changed}
        id={"#{@ctx.id}-node-match-diff"}
        class="self-start"
      />
      <span class="flex items-center gap-1.5">
        <.icon name="hero-funnel" class="h-3.5 w-3.5 flex-none text-gray-500 dark:text-gray-400" />
        <span class="alternera-flow-node-name">Match</span>
        <span :if={@conditions != []} class="alternera-flow-node-id">
          {length(@conditions)} {if length(@conditions) == 1, do: "condition", else: "conditions"}
        </span>
      </span>
      <span class="alternera-flow-node-id">{@host_text}</span>
      <span class="alternera-flow-node-summary">
        <%!-- A private pipeline matches nothing (`Pipelines.Private`). --%>
        {cond do
          @private? -> "no request: only called"
          @conditions == [] -> "every request"
          true -> @summary
        end}
      </span>
    </button>
    """
  end

  # Matched or not, in words, coloured as the Preview panel's Match badge
  # and an applied step: a request the pipeline does not take is no
  # failure, so it is gray.
  attr :matched?, :boolean, required: true

  def match_pill(assigns) do
    ~H"""
    <.alternera_badge
      color={if(@matched?, do: "green", else: "gray")}
      class="self-start whitespace-nowrap"
    >
      {if @matched?, do: "matched", else: "not matched"}
    </.alternera_badge>
    """
  end

  # The draft's stored form has atom keys; so has the saved pipeline.
  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  @doc """
  The flow's Edit, and in its place while editing the draft's Save (Create
  for a new pipeline) and Discard (`FlowEditing`); in Tests, an Edit of
  the picked test instead, never the pipeline's, and while that test is
  edited its Save, Discard and Done (`FlowTestSidebar.footer/1`). For a bottom bar
  that is `flex-row-reverse`, as the Workbench footer and the page's are:
  the first is drawn rightmost. Nothing for a flow that cannot be edited.
  """
  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :state, :map, required: true
  attr :target, :any, default: nil

  attr :dom_prefix, :string,
    default: "",
    doc: "the Workbench pane's prefix of the Parallel editor"

  def edit_actions(assigns) do
    cond do
      FlowTestEditing.open?(assigns.state) -> test_editing_actions(assigns)
      assigns.state.details_tab == :tests -> test_actions(assigns)
      true -> pipeline_actions(assigns)
    end
  end

  # A test being edited: its Save, Discard and Done (`FlowTestSidebar.footer/1`).
  defp test_editing_actions(assigns) do
    ~H"""
    <FlowTestSidebar.footer id={@id} flow={@state} target={@target} dom_prefix={@dom_prefix} />
    """
  end

  # Tests edits a test and nothing else: one Edit, on the picked test
  # (`FlowTestEditing`), in every layout, and none with no test picked or for
  # a member who may not change it.
  defp test_actions?(%{details_tab: :tests, tests: %{} = tests} = state) do
    case FlowTests.picked(state) do
      {test, _result} -> tests.can_write? and not tests.masked? and FlowTests.own?(state, test)
      nil -> false
    end
  end

  defp test_actions?(_state), do: false

  defp test_actions(%{state: state} = assigns) do
    assigns =
      assign(assigns, :test, if(test_actions?(state), do: elem(FlowTests.picked(state), 0)))

    ~H"""
    <button
      :if={@test}
      type="button"
      id={"#{@id}-test-edit"}
      phx-click="flow_test_edit"
      phx-value-id={@test.id}
      phx-target={@target}
      class="alternera-btn alternera-btn-primary w-full sm:w-auto"
      title="Change this test, not the pipeline"
    >
      <.icon name="hero-pencil" class="w-4 h-4 mr-1" /> Edit
    </button>
    """
  end

  # Parallel: the editor's footer, its Save submitting its form
  # (`PipelineEditorHost.save_bar/1`), whatever the tab.
  defp pipeline_actions(%{state: %{layout: layout} = state} = assigns)
       when layout in [:parallel, :text] do
    assigns =
      assign(assigns,
        warnings: FlowParallel.save_warnings(state),
        can_save: FlowParallel.can_save?(state)
      )

    ~H"""
    <PipelineEditorHost.save_bar
      id_prefix={"#{@id}-parallel"}
      form_id={@dom_prefix <> "pipeline-editor-form"}
      warnings_id={"#{@id}-parallel-save-warnings"}
      warning_id_prefix={"#{@id}-parallel-save-warning"}
      warnings={@warnings}
      can_save={@can_save}
      dirty={@state.parallel.host.dirty}
      save_label={if FlowState.new?(@state), do: "Create", else: "Save"}
    />
    """
  end

  defp pipeline_actions(%{state: %{details_tab: tab}} = assigns)
       when tab in [:history, :executions],
       do: ~H""

  defp pipeline_actions(assigns) do
    assigns =
      assign(assigns,
        dirty?: assigns.state.draft != nil and assigns.state.draft.dirty?,
        release_control: Releases.control?(assigns.state.tenant_id)
      )

    ~H"""
    <button
      :if={FlowEditing.can_edit?(@state) and not @state.editing?}
      type="button"
      id={"#{@id}-edit"}
      phx-click="flow_edit"
      phx-target={@target}
      class="alternera-btn alternera-btn-primary w-full sm:w-auto"
      title={
        if FlowRequestDraft.draft?(@state),
          do: "Change the request's draft here: the pipeline stays as it is",
          else: "Change the pipeline here: the changes go into its draft"
      }
    >
      <.icon name="hero-pencil" class="w-4 h-4 mr-1" /> Edit
    </button>
    <DraftUpToDate.button
      :if={FlowEditing.can_edit?(@state) and FlowRequestDraft.behind?(@state)}
      id={"#{@id}-up-to-date"}
      for={"#{@id}-update"}
      class="w-full sm:w-auto"
    />
    <%!-- A request's draft with nothing unsaved goes into its pipeline from
         here too, asked as on the request's page. --%>
    <.alternera_button
      :if={FlowEditing.can_edit?(@state) and FlowRequestDraft.ready?(@state)}
      id={"#{@id}-into-pipeline"}
      variant="secondary"
      busy
      phx-click="flow_put_into_pipeline"
      phx-value-read={
        FlowRequestDraft.read_mark(
          FlowRequestDraft.row(@state),
          FlowRequestDraft.alert_rules(@state)
        )
      }
      phx-target={@target}
      data-confirm={
        FlowRequestDraft.into_confirm(
          @state.pipeline.name,
          FlowRequestDraft.row(@state),
          @release_control,
          FlowRequestDraft.alert_rules(@state)
        )
      }
      class="w-full sm:w-auto"
    >
      {FlowRequestDraft.into_label(@release_control)}
    </.alternera_button>
    <%= if @state.editing? do %>
      <button
        type="button"
        id={"#{@id}-edit-save"}
        phx-click="flow_save"
        phx-target={@target}
        disabled={not @dirty?}
        class="alternera-btn alternera-btn-primary w-full sm:w-auto"
      >
        {if FlowState.new?(@state), do: "Create", else: "Save"}
      </button>
      <%!-- A new pipeline is only its draft: nothing to discard back to,
           no saved flow to go back to. --%>
      <button
        :if={not FlowState.new?(@state)}
        type="button"
        id={"#{@id}-edit-discard"}
        phx-click="flow_discard"
        phx-target={@target}
        disabled={not @dirty?}
        data-confirm="Discard the draft's unsaved changes? Everyone editing this pipeline loses them."
        class="alternera-btn alternera-btn-danger-outline w-full sm:w-auto"
      >
        Discard
      </button>
    <% end %>
    """
  end

  @doc """
  The Workbench tab's question while it closes on unsaved changes of the
  pipeline (`FlowEditing.request_close/1`), the pipeline editor's tab's. A new
  pipeline has no draft to keep and its Create is the footer's, so it offers
  Keep editing and Discard.
  """
  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :state, :map, required: true
  attr :target, :any, default: nil

  def close_question(assigns) do
    assigns = assign(assigns, :saved?, not FlowState.new?(assigns.state))

    ~H"""
    <div id={"#{@id}-close-warning"} class="flex min-w-0 max-w-full flex-col gap-2">
      <p class="flex items-start gap-2 text-sm text-gray-800 dark:text-gray-200">
        <.icon name="hero-exclamation-triangle" class="size-5 shrink-0 text-amber-500" />
        <span :if={not @saved?}>
          This pipeline is not created yet. Keep editing to create it, or discard it.
        </span>
        <span :if={@saved?}>
          This draft has unsaved changes. Close and keep the draft to come back to them, or discard them for everyone in this draft.
        </span>
      </p>
      <div class="flex flex-wrap items-center justify-end gap-2">
        <button
          type="button"
          id={"#{@id}-close-stay"}
          phx-click="flow_close_stay"
          phx-target={@target}
          class="alternera-btn alternera-btn-secondary shrink-0"
        >
          Keep editing
        </button>
        <button
          type="button"
          id={"#{@id}-close-discard"}
          phx-click="flow_close_discard"
          phx-target={@target}
          class="alternera-btn alternera-btn-danger-outline shrink-0"
        >
          Discard and close
        </button>
        <button
          :if={@saved?}
          type="button"
          id={"#{@id}-close-keep"}
          phx-click="flow_close_keep"
          phx-target={@target}
          class="alternera-btn alternera-btn-outline shrink-0"
        >
          Close and keep the draft
        </button>
        <button
          :if={@saved?}
          type="button"
          id={"#{@id}-close-save"}
          phx-click="flow_close_save"
          phx-target={@target}
          class="alternera-btn alternera-btn-primary shrink-0"
        >
          Save and close
        </button>
      </div>
    </div>
    """
  end

  @doc """
  Whether `edit_actions/1` draws anything: nothing in History or Executions,
  which edit nothing. While a test is being edited, its Save, Discard and
  Done, which touch the test alone; else in Tests only the picked test's
  Edit.
  """
  @spec edit_actions?(map()) :: boolean()
  def edit_actions?(state) do
    cond do
      FlowTestEditing.open?(state) -> true
      state.details_tab == :tests -> test_actions?(state)
      true -> pipeline_actions?(state)
    end
  end

  defp pipeline_actions?(%{layout: layout}) when layout in [:parallel, :text], do: true

  defp pipeline_actions?(%{details_tab: tab}) when tab in [:history, :executions, :alerts],
    do: false

  defp pipeline_actions?(state), do: state.editing? or FlowEditing.can_edit?(state)

  attr :id, :string, required: true
  attr :gap, :any, required: true, doc: "`{ran, drawn}` or nil"

  defp revision_gap_note(%{gap: {ran, drawn}} = assigns) do
    assigns = assign(assigns, ran: ran, drawn: drawn)

    ~H"""
    <div
      id={"#{@id}-preview-revision-gap"}
      role="note"
      class="flex flex-wrap items-center gap-2 border-b border-gray-200 border-l-4 border-l-amber-500 bg-white px-3 py-1.5 text-xs text-gray-800 dark:border-gray-700 dark:bg-gray-900/60 dark:text-gray-100"
    >
      <.icon
        name="hero-exclamation-triangle"
        class="h-4 w-4 shrink-0 text-amber-600 dark:text-amber-400"
      />
      <span class="flex-1">
        This exchange went through revision {@ran}; the preview runs {drawn_text(@drawn)}. Steps that differ from revision {@ran} have no recorded calls, so the preview may answer otherwise than the exchange did.
      </span>
    </div>
    """
  end

  defp revision_gap_note(assigns), do: ~H""

  defp drawn_text({:draft, base}), do: "this draft, taken from revision #{base}"
  defp drawn_text(revision), do: "revision #{revision}"

  attr :id, :string, required: true
  attr :gap, :map, default: nil

  defp recorded_gap_note(%{gap: %{}} = assigns) do
    ~H"""
    <div
      id={"#{@id}-recorded-gap"}
      role="note"
      class="flex flex-wrap items-center gap-2 border-b border-gray-200 border-l-4 border-l-amber-500 bg-white px-3 py-1.5 text-xs text-gray-800 dark:border-gray-700 dark:bg-gray-900/60 dark:text-gray-100"
    >
      <.icon
        name="hero-exclamation-triangle"
        class="h-4 w-4 shrink-0 text-amber-600 dark:text-amber-400"
      />
      <span class="flex-1">
        <%= case @gap.reason do %>
          <% :draft -> %>
            A draft of the pipeline ran, not a saved revision:
          <% :no_revision -> %>
            This execution was recorded before revisions were kept:
          <% :not_kept -> %>
            Revision {@gap.revision}, the one that ran, is not kept:
        <% end %>
        its outcomes are laid over the pipeline as it is now.
        <span :if={@gap.unplaced != []} id={"#{@id}-recorded-gap-unplaced"}>
          Not placed: {Enum.join(@gap.unplaced, ", ")}.
        </span>
      </span>
    </div>
    """
  end

  defp recorded_gap_note(assigns), do: ~H""

  # The row under the toolbar: the saved revision, when and by whom
  # (`FlowState.saved`), whether editing or not; in edit mode
  # (`FlowEditing`) also what the draft holds and its save check (the
  # buttons are `edit_actions/1`, in the bottom bar); and the last notice.
  attr :id, :string, required: true
  attr :state, :map, required: true
  attr :target, :any, required: true
  attr :current_user, :any, default: nil

  defp edit_bar(assigns) do
    draft = assigns.state.draft

    assigns =
      assign(assigns,
        dirty?: draft != nil and draft.dirty?,
        changes: (draft && draft.changes) || 0,
        problems: FlowEditing.problems(draft),
        diverged: draft && draft[:diverged],
        saved: Map.get(assigns.state, :saved),
        request_draft: FlowRequestDraft.of(assigns.state)
      )

    ~H"""
    <%!-- `-edit-bar` while editing, as it was; `-saved-bar` when the row
         only names the saved revision. --%>
    <div
      :if={(@state.editing? or @saved) || @request_draft}
      id={if(@state.editing?, do: "#{@id}-edit-bar", else: "#{@id}-saved-bar")}
      class="flex flex-wrap items-center gap-2 border-b border-gray-200 bg-white px-3 py-1.5 text-xs dark:border-gray-700 dark:bg-gray-800"
    >
      <span :if={@state.editing?} class="alternera-pill alternera-pill-amber">Editing</span>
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
        class="alternera-btn alternera-btn-secondary alternera-btn-xs ml-auto"
      >
        Rules
      </.link>
      <%!-- Leaving the page with changes asks the browser first
           (`UnsavedGuard`); the draft itself stays. --%>
      <div
        :if={@dirty?}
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
      <span :if={@state.editing?} id={"#{@id}-edit-changes"} class="text-gray-600 dark:text-gray-300">
        <%= cond do %>
          <% not @dirty? -> %>
            No unsaved changes.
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
        :if={inline_notice?(@state.edit_notice)}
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

  # A pipeline drawn inside the wrappers: its three sections, its On error
  # under them when it has any, the next pipeline inside its Continue.
  attr :frame, :map, required: true
  attr :inner, :list, required: true
  attr :ctx, :map, required: true

  defp flow_frame(assigns) do
    # On error's list belongs to this pipeline's own frame only.
    assigns = assign(assigns, :raises, if(assigns.frame.target?, do: assigns.ctx.raises))

    ~H"""
    <div
      id={"#{@ctx.id}-frame-#{@frame.scope || "self"}"}
      class={["alternera-flow-frame", @frame.target? && "alternera-flow-frame-self"]}
    >
      <header class="alternera-flow-frame-head">
        <%= if @frame.target? do %>
          <span class="alternera-flow-node-name">{@frame.pipeline.name}</span>
          <span class="alternera-pill alternera-pill-blue">This pipeline</span>
        <% else %>
          <.link
            navigate={flow_path(@frame.pipeline.id, @ctx.link_exchange, @ctx.view)}
            data-workbench-open={workbench_key(@frame.pipeline.id, @ctx.link_exchange, @ctx.view)}
            class="alternera-flow-node-name hover:underline"
            title="This pipeline's own flow"
          >
            {@frame.pipeline.name}
          </.link>
          <span class="alternera-pill alternera-pill-gray" title={frame_class_title(@frame.class)}>
            {frame_class_label(@frame.class)}
          </span>
          <.alternera_badge
            :if={@ctx.recorded_wrappers? and @frame.class != :call}
            id={"#{@ctx.id}-frame-#{@frame.scope}-recorded"}
            color="amber"
            title="The preview runs this pipeline alone: this wrapper shows what it recorded on the exchange"
          >
            recorded
          </.alternera_badge>
        <% end %>
        <span :if={@frame.class != :call} class="alternera-flow-node-id">P{@frame.pipeline.priority}</span>
        <%!-- A wrapper drawn around the flow takes itself off the canvas. --%>
        <button
          :if={not @frame.target? and @frame.class != :call}
          type="button"
          id={"#{@ctx.id}-frame-#{@frame.scope}-hide"}
          phx-click="hide_wrapper"
          phx-value-id={@frame.pipeline.id}
          phx-target={@ctx.target}
          title="Stop drawing this pipeline around the flow"
          class="alternera-btn alternera-btn-outline alternera-btn-xs ml-auto"
        >
          <.icon name="hero-eye-slash" class="w-3.5 h-3.5 mr-1" /> Hide
        </button>
      </header>
      <div class="alternera-flow-seq" style={pair_room(FlowGraph.pair_lines(@frame.flow))}>
        <%= for {section, index} <- Enum.with_index(@frame.flow.sections) do %>
          <div :if={index > 0} class="alternera-flow-arrow" aria-hidden="true"></div>
          <.flow_section
            section={section}
            scope={@frame.scope}
            owner={owner(@frame)}
            inner={@inner}
            ctx={@ctx}
          />
        <% end %>
      </div>
      <.flow_section
        :if={@frame.flow.on_error.nodes != [] or (@raises != nil and @raises.types != [])}
        section={@frame.flow.on_error}
        raises={@raises}
        scope={@frame.scope}
        owner={owner(@frame)}
        inner={[]}
        ctx={@ctx}
      />
    </div>
    """
  end

  # The brackets joining an opener in Before to its Close in After, above
  # the row (left of it, vertical): the server names both ends and how far
  # out each goes (`FlowGraph.pair_lines/1`), `FlowCanvas` measures the two
  # cards and draws the lines into the svg, which no patch touches. The
  # list stays hidden; it is the hook's input and the tests' handle.
  attr :id, :string, required: true
  attr :lines, :list, required: true

  defp pair_lines(%{lines: []} = assigns), do: ~H""

  defp pair_lines(assigns) do
    ~H"""
    <svg
      id={"#{@id}-pair-lines-svg"}
      class="alternera-flow-pair-svg"
      phx-update="ignore"
      data-flow-pair-svg
      aria-hidden="true"
    ></svg>
    <div id={"#{@id}-pair-lines"} class="hidden" data-flow-pair-lines>
      <span
        :for={line <- @lines}
        id={"#{@id}-pair-line-#{line.key}"}
        data-flow-pair-line
        data-from={line.from}
        data-to={line.to}
        data-level={line.level}
        data-label={line.id}
      ></span>
    </div>
    """
  end

  # The room a sequence leaves before itself for its pairs' brackets
  # (`.alternera-flow-seq` reads it): one step per level.
  defp pair_room([]), do: nil

  defp pair_room(lines),
    do: "--flow-pair-levels: #{lines |> Enum.map(& &1.level) |> Enum.max() |> Kernel.+(1)}"

  # The pairs on the canvas: the pipeline's own, or each frame's when it is
  # drawn among its wrappers.
  defp canvas_pair_lines(state) do
    case wrapper_frames(state) do
      [] -> FlowGraph.pair_lines(state.flow)
      frames -> Enum.flat_map(frames, &FlowGraph.pair_lines(&1.flow))
    end
  end

  # On error's list (`OnErrorRaises`) of the pipeline drawn: the draft
  # in edit mode, else the pipeline or the revision shown.
  defp raises_summary(state), do: OnErrorRaises.summary(state.drawn_from)

  # What the pipeline may answer (`ResponsesList`): the pipeline drawn,
  # and what its wrappers and the proxy answer as `FlowState` read them.
  defp responses_summary(state) do
    ResponsesList.summary(
      state.drawn_from,
      Map.get(state, :responses_around, []),
      Map.get(state, :responses_proxy, []),
      nil,
      state.tenant_id
    )
  end

  # A step the list names is picked on the canvas, as a click on it does.
  defp raises_source_attrs(target) do
    fn source ->
      ["phx-click": "select_node", "phx-value-path": source.path, "phx-target": target]
    end
  end

  # A wrapper's or a callee's sections are named after their pipeline too,
  # so a screen reader's list of regions does not hold three of each.
  defp owner(%{target?: true}), do: nil
  defp owner(%{pipeline: %{name: name}}), do: name
  defp owner(_frame), do: nil

  attr :section, :map, required: true
  attr :scope, :string, default: nil, doc: "the frame's scope among wrappers; nil for none"
  attr :owner, :string, default: nil, doc: "the frame's pipeline name; nil for this pipeline"
  attr :inner, :list, required: true
  attr :ctx, :map, required: true

  attr :raises, :map,
    default: nil,
    doc:
      "On error's: the errors that can arrive there (`OnErrorRaises.summary/1`), nil for none drawn"

  defp flow_section(assigns) do
    ~H"""
    <section
      id={"#{@ctx.id}-section-#{if @scope, do: "#{@scope}-"}#{@section.key}"}
      class={["alternera-flow-section", @section.key == :on_error && "alternera-flow-section-error"]}
      aria-label={if(@owner, do: "#{@owner}: #{@section.label}", else: @section.label)}
    >
      <header class="alternera-flow-section-label">
        {@section.label}
      </header>
      <OnErrorRaises.raises_list
        :if={@raises}
        id={"#{@ctx.id}-on_error-raises"}
        summary={@raises}
        source_attrs={@ctx.raises_source_attrs}
        switch_attrs={
          if(@ctx.edit?, do: ["phx-click": "flow_add_error_switch", "phx-target": @ctx.target])
        }
        single_line
        class="mb-2 w-[34rem] max-w-full"
      />
      <.flow_seq
        nodes={@section.nodes}
        list={@section.list}
        pivot_list?={@section.pivot_list?}
        where={if(@owner, do: "#{@owner}: #{@section.label}", else: @section.label)}
        inner={@inner}
        ctx={@ctx}
      />
    </section>
    """
  end

  attr :nodes, :list, required: true
  attr :list, :string, required: true, doc: "the list drawn (`FlowGraph`'s `list`)"
  attr :pivot_list?, :boolean, required: true

  attr :where, :string,
    required: true,
    doc: "the list's name, for its empty place's label: a section, or a branch of a step"

  attr :inner, :list, required: true
  attr :ctx, :map, required: true

  # In edit mode a list of this pipeline has a place before, between and
  # after its nodes (`drop_place/1`); one holding the response's source has none.
  defp flow_seq(assigns) do
    assigns = assign(assigns, :slots?, slots?(assigns.ctx, assigns.list, assigns.pivot_list?))

    ~H"""
    <div class="alternera-flow-seq" data-flow-list={@slots? && @list}>
      <div :if={@nodes == []} class="alternera-flow-empty">No steps</div>
      <.drop_place
        :if={@slots?}
        list={@list}
        index={0}
        label={slot_label(@nodes, 0, @where)}
        ctx={@ctx}
      />
      <%= for {node, index} <- Enum.with_index(@nodes) do %>
        <div :if={index > 0} class="alternera-flow-arrow" aria-hidden="true"></div>
        <%= if @slots? and index > 0 do %>
          <.drop_place
            list={@list}
            index={index}
            label={slot_label(@nodes, index, @where)}
            ctx={@ctx}
          />
          <div class="alternera-flow-arrow" aria-hidden="true"></div>
        <% end %>
        <%!-- The step being edited carries its live result under it
             (`node_result/1`), anchored to it, out of the layout. --%>
        <%= if Map.has_key?(@ctx.canvas, node.path) do %>
          <div class="alternera-flow-node-anchor">
            <.flow_node node={node} inner={@inner} ctx={@ctx} />
            <.node_result id={"#{@ctx.id}-result-#{node.path}"} rows={@ctx.canvas[node.path]} />
          </div>
        <% else %>
          <.flow_node node={node} inner={@inner} ctx={@ctx} />
        <% end %>
      <% end %>
      <.drop_place
        :if={@slots? and @nodes != []}
        list={@list}
        index={length(@nodes)}
        label={slot_label(@nodes, length(@nodes), @where)}
        ctx={@ctx}
      />
    </div>
    """
  end

  defp slots?(%{edit?: true}, list, false), do: elem(FlowState.split_scope(list), 0) == nil
  defp slots?(_ctx, _list, _pivot_list?), do: false

  # A place's name says where a step goes: by the steps around it, or in an
  # empty list by the list. Every place of a flow reads "Add a step here" on
  # screen, where its position says the rest; a screen reader and the
  # command palette have only the name, and the palette kept one of twenty.
  defp slot_label([], _index, where), do: "Add a step to #{where}"
  defp slot_label([first | _], 0, _where), do: "Add a step before #{node_ref(first)}"

  defp slot_label(nodes, index, _where) when index >= length(nodes),
    do: "Add a step after #{nodes |> List.last() |> node_ref()}"

  defp slot_label(nodes, index, _where),
    do:
      "Add a step between #{node_ref(Enum.at(nodes, index - 1))} and #{node_ref(Enum.at(nodes, index))}"

  defp node_ref(node), do: Map.get(node, :id) || Map.get(node, :name) || "a step"

  # A step's name in the command palette: its kind and id ("Step: Script
  # canonical"). Its on-screen text adds a summary, and its title a
  # description, which would otherwise name it there.
  defp step_palette_label(node),
    do:
      "Step: " <> Enum.join(Enum.reject([node.name, Map.get(node, :id)], &(&1 in [nil, ""])), " ")

  # A place a step may go: a click opens the step picker for it; a step
  # dragged onto it moves there (`FlowCanvas`).
  attr :list, :string, required: true
  attr :index, :integer, required: true
  attr :label, :string, required: true, doc: "where it adds (`slot_label/3`)"
  attr :ctx, :map, required: true

  defp drop_place(assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@ctx.id}-slot-#{@list}-#{@index}"}
      class="alternera-flow-slot"
      data-flow-slot
      data-list={@list}
      data-index={@index}
      data-active={@ctx.adding == {@list, @index} && "true"}
      phx-click="flow_add_at"
      phx-value-list={@list}
      phx-value-index={@index}
      phx-target={@ctx.target}
      aria-label={@label}
      title="Add a step here, or drop a step here to move it"
    >
      <.icon name="hero-plus" class="h-3 w-3" />
    </button>
    """
  end

  # Whether a node can be dragged to another place: in edit mode, a node
  # of this pipeline that is not the step the response comes from.
  defp draggable?(%{path: path} = node, %{edit?: true}),
    do: elem(FlowState.split_scope(path), 0) == nil and not (node.kind == :step and node.pivot?)

  defp draggable?(_node, _ctx), do: false

  # Who else is in a step of this pipeline's draft and what an agent changed
  # there (`FlowState.collab/3`). A wrapper's or a callee's steps are not in
  # the draft: their paths carry a scope (`FlowGraph.build/2`, `"w0:before/1"`).
  defp draft_node(node, %{collab: %{}}) do
    if not String.contains?(node.path |> String.split("/") |> hd(), ":"), do: node[:step_id]
  end

  defp draft_node(_node, _ctx), do: nil

  defp editing_accent(node, ctx),
    do: EditingPresence.node_accent(ctx.collab, draft_node(node, ctx))

  # A step a refused save names, until it is fixed: its card is marked and
  # says so in words, the messages in its title (its details list them).
  defp unsaveable?(node, ctx), do: FlowEditing.node_save_errors(ctx.save_errors, node) != []

  attr :node, :map, required: true
  attr :ctx, :map, required: true

  defp save_errors_pill(assigns) do
    assigns =
      assign(
        assigns,
        :errors,
        FlowEditing.node_save_errors(assigns.ctx.save_errors, assigns.node)
      )

    ~H"""
    <span
      :if={@errors != []}
      id={"#{@ctx.id}-node-#{@node.path}-save-errors"}
      class="alternera-pill alternera-pill-orange inline-flex items-center gap-0.5 self-start"
      title={Enum.join(@errors, "\n")}
    >
      <.icon name="hero-exclamation-triangle" class="h-3 w-3" /> Fix to save
    </span>
    """
  end

  attr :node, :map, required: true
  attr :ctx, :map, required: true

  defp editing_badges(assigns) do
    ~H"""
    <EditingPresence.node_badges
      id={"#{@ctx.id}-node-#{@node.path}-editing"}
      node={draft_node(@node, @ctx)}
      collab={@ctx.collab}
    />
    """
  end

  attr :node, :map, required: true
  attr :inner, :list, required: true
  attr :ctx, :map, required: true

  # A callee opened in its Call step fades and grows in; closing it is
  # immediate.
  @call_open JS.transition(
               {"transition duration-150 ease-out motion-reduce:transition-none",
                "opacity-0 scale-95", "opacity-100 scale-100"},
               time: 150
             )

  # The context chips a node shows before counting the rest.
  @context_chips 3
  # A context value on a chip is cut here, so a 64 KB value is not sent in
  # the chip as well as in its title; CSS truncates what still does not fit.
  @context_value_graphemes 80

  # A Call step with its callee drawn inside it (the Called pipelines
  # switch): the step heads a box holding the called pipeline's flow.
  defp flow_node(%{node: %{kind: :step, path: path}, ctx: %{calls: calls}} = assigns)
       when is_map_key(calls, path) do
    assigns =
      assign(assigns,
        frame:
          assigns.ctx.calls |> Map.fetch!(path) |> Map.merge(%{class: :call, target?: false}),
        call_open: @call_open
      )

    ~H"""
    <div
      id={"#{@ctx.id}-node-#{@node.path}"}
      class={[
        "alternera-flow-container alternera-flow-call",
        @node.note && "alternera-flow-node-inactive",
        idle?(@node, @ctx) && "alternera-flow-node-idle",
        editing_accent(@node, @ctx),
        unsaveable?(@node, @ctx) && "alternera-flow-node-unsaveable",
        tested?(@node, @ctx) && "alternera-flow-node-tested"
      ]}
    >
      <.editing_badges node={@node} ctx={@ctx} />
      <.save_errors_pill node={@node} ctx={@ctx} />
      <div class="flex items-stretch border-b border-gray-200 dark:border-gray-700">
        <.call_toggle node={@node} ctx={@ctx} open />
        <button
          type="button"
          data-flow-node={@node.path}
          data-palette-label={step_palette_label(@node)}
          data-place={"step:#{@node.id}"}
          data-flow-draggable={draggable?(@node, @ctx) && "true"}
          class="alternera-flow-container-head flex-1 border-b-0 pl-1"
          title={@node.description || @node.summary}
        >
          <span class="alternera-flow-node-name">{@node.name}</span>
          <span class="alternera-flow-node-id">{@node.id}</span>
          <.outcome_pill outcome={outcome(@node, @ctx)} />
          <.context_chips node={@node} ctx={@ctx} />
          <.node_inputs node={@node} ctx={@ctx} />
        </button>
      </div>
      <%!-- Fades in when the callee is opened (`@call_open`). --%>
      <div
        id={"#{@ctx.id}-call-body-#{@node.path}"}
        class="origin-top-left p-2"
        phx-mounted={@call_open}
      >
        <.flow_frame frame={@frame} inner={[]} ctx={@ctx} />
      </div>
    </div>
    """
  end

  # A Call step whose callee exists: the callee's name is a link to its
  # flow (a Workbench tab, else the page), so the node is a plain box
  # rather than a button, which may hold no link. `FlowCanvas` picks it on
  # a click outside the link; the step's name is a button of its own, the
  # keyboard's and a screen reader's way in, whose click bubbles to the box.
  defp flow_node(%{node: %{kind: :step, calls: id}, ctx: %{called: called}} = assigns)
       when is_binary(id) and is_map_key(called, id) do
    assigns = assign(assigns, :callee, called[id])

    ~H"""
    <div
      id={"#{@ctx.id}-node-#{@node.path}"}
      data-flow-node={@node.path}
      data-place={"step:#{@node.id}"}
      data-flow-draggable={draggable?(@node, @ctx) && "true"}
      class={[
        "alternera-flow-node relative",
        @node.note && "alternera-flow-node-inactive",
        idle?(@node, @ctx) && "alternera-flow-node-idle",
        editing_accent(@node, @ctx),
        unsaveable?(@node, @ctx) && "alternera-flow-node-unsaveable",
        tested?(@node, @ctx) && "alternera-flow-node-tested"
      ]}
      data-diff={diff_mark(@node, @ctx)}
      title={@node.description || call_verb(@node) <> @callee}
    >
      <.editing_badges node={@node} ctx={@ctx} />
      <.save_errors_pill node={@node} ctx={@ctx} />
      <.call_toggle
        :if={MapSet.member?(@ctx.closed_calls, @node.path)}
        node={@node}
        ctx={@ctx}
        open={false}
        class="absolute right-1 top-1"
      />
      <FlowHistoryPanel.diff_badge
        :if={diff_mark(@node, @ctx)}
        mark={diff_mark(@node, @ctx)}
        class="self-start"
      />
      <.outcome_pill
        outcome={outcome(@node, @ctx)}
        call_us={call_us(@node, @ctx)}
        call_title={call_title(@node)}
      />
      <button
        type="button"
        data-flow-node-pick
        data-palette-label={step_palette_label(@node)}
        class="flex max-w-full cursor-pointer flex-col items-start gap-0.5 rounded text-left focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500"
      >
        <span class="alternera-flow-node-name">{@node.name}</span>
        <span class="alternera-flow-node-id">{@node.id}</span>
      </button>
      <span class="alternera-flow-node-summary">
        Calls
        <.link
          id={"#{@ctx.id}-callee-#{@node.path}"}
          navigate={flow_path(@node.calls, @ctx.link_exchange, @ctx.view)}
          data-workbench-open={workbench_key(@node.calls, @ctx.link_exchange, @ctx.view)}
          class="font-medium text-blue-600 hover:underline dark:text-blue-400"
          title={"Open the flow of " <> @callee}
        >
          {@callee}
        </.link>
      </span>
      <span :if={@node.note} class="alternera-pill alternera-pill-gray mt-1 self-start">{@node.note}</span>
      <.context_chips node={@node} ctx={@ctx} />
      <.node_inputs node={@node} ctx={@ctx} />
    </div>
    """
  end

  # A Script step that calls pipelines from its source: each callee's name
  # is a link to its flow, as a Call step's is, so the node is a box with a
  # pick button rather than a button (which may hold no link). A target no
  # pipeline answers to stays plain text. With its callees drawn in it (the
  # Called pipelines switch, or its own toggle), the step heads a box
  # holding each callee's flow, in the order the script names them.
  defp flow_node(%{node: %{kind: :step, lanes: [], script_calls: [_ | _]}} = assigns) do
    frames =
      for index <- 0..(length(assigns.node.script_calls) - 1),
          frame = Map.get(assigns.ctx.calls, FlowGraph.script_call_key(assigns.node.path, index)),
          frame != nil,
          do: Map.merge(frame, %{class: :call, target?: false})

    assigns = assign(assigns, frames: frames, call_open: @call_open)

    ~H"""
    <div
      :if={@frames != []}
      id={"#{@ctx.id}-node-#{@node.path}"}
      class={[
        "alternera-flow-container alternera-flow-call",
        @node.note && "alternera-flow-node-inactive",
        idle?(@node, @ctx) && "alternera-flow-node-idle",
        editing_accent(@node, @ctx),
        unsaveable?(@node, @ctx) && "alternera-flow-node-unsaveable",
        tested?(@node, @ctx) && "alternera-flow-node-tested"
      ]}
    >
      <.editing_badges node={@node} ctx={@ctx} />
      <.save_errors_pill node={@node} ctx={@ctx} />
      <div class="flex items-stretch border-b border-gray-200 dark:border-gray-700">
        <.call_toggle node={@node} ctx={@ctx} open />
        <div
          data-flow-node={@node.path}
          data-place={"step:#{@node.id}"}
          data-flow-draggable={draggable?(@node, @ctx) && "true"}
          class="alternera-flow-container-head flex-1 border-b-0 pl-1"
          title={@node.description || summary(@node, @ctx.called, @ctx.script_called)}
        >
          <button
            type="button"
            data-flow-node-pick
            data-palette-label={step_palette_label(@node)}
            class="flex max-w-full cursor-pointer flex-col items-start gap-0.5 rounded text-left focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500"
          >
            <span class="alternera-flow-node-name">{@node.name}</span>
            <span class="alternera-flow-node-id">{@node.id}</span>
          </button>
          <.outcome_pill outcome={outcome(@node, @ctx)} />
          <.script_callees node={@node} ctx={@ctx} />
          <.context_chips node={@node} ctx={@ctx} />
          <.node_inputs node={@node} ctx={@ctx} />
        </div>
      </div>
      <%!-- Fades in when the callees are opened (`@call_open`). --%>
      <div
        id={"#{@ctx.id}-call-body-#{@node.path}"}
        class="origin-top-left flex flex-col gap-2 p-2"
        phx-mounted={@call_open}
      >
        <.flow_frame :for={frame <- @frames} frame={frame} inner={[]} ctx={@ctx} />
      </div>
    </div>
    <div
      :if={@frames == []}
      id={"#{@ctx.id}-node-#{@node.path}"}
      data-flow-node={@node.path}
      data-place={"step:#{@node.id}"}
      data-flow-draggable={draggable?(@node, @ctx) && "true"}
      class={[
        "alternera-flow-node relative",
        @node.pivot? && "alternera-flow-node-pivot",
        @node.note && "alternera-flow-node-inactive",
        idle?(@node, @ctx) && "alternera-flow-node-idle",
        editing_accent(@node, @ctx),
        unsaveable?(@node, @ctx) && "alternera-flow-node-unsaveable",
        tested?(@node, @ctx) && "alternera-flow-node-tested"
      ]}
      data-diff={diff_mark(@node, @ctx)}
      title={@node.description || summary(@node, @ctx.called, @ctx.script_called)}
    >
      <.editing_badges node={@node} ctx={@ctx} />
      <.save_errors_pill node={@node} ctx={@ctx} />
      <FlowHistoryPanel.diff_badge
        :if={diff_mark(@node, @ctx)}
        mark={diff_mark(@node, @ctx)}
        class="self-start"
      />
      <.outcome_pill
        outcome={outcome(@node, @ctx)}
        call_us={call_us(@node, @ctx)}
        call_title={call_title(@node)}
      />
      <.call_toggle
        :if={MapSet.member?(@ctx.closed_calls, @node.path)}
        node={@node}
        ctx={@ctx}
        open={false}
        class="absolute right-1 top-1"
      />
      <button
        type="button"
        data-flow-node-pick
        data-palette-label={step_palette_label(@node)}
        class="flex max-w-full cursor-pointer flex-col items-start gap-0.5 rounded text-left focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-blue-500"
      >
        <span class="alternera-flow-node-name">{@node.name}</span>
        <span class="alternera-flow-node-id">{@node.id}</span>
      </button>
      <.script_callees node={@node} ctx={@ctx} />
      <span :if={@node.note} class="alternera-pill alternera-pill-gray mt-1 self-start">{@node.note}</span>
      <.context_chips node={@node} ctx={@ctx} />
      <.output_chips node={@node} ctx={@ctx} />
      <.node_inputs node={@node} ctx={@ctx} />
      <.test_facts path={@node.path} ctx={@ctx} />
    </div>
    <%= if @node.continue? and @inner != [] do %>
      <div class="alternera-flow-arrow" aria-hidden="true"></div>
      <.flow_frame frame={hd(@inner)} inner={tl(@inner)} ctx={@ctx} />
    <% end %>
    """
  end

  # A step with lanes, a For each that holds its own steps, is drawn as a
  # container is, below.
  #
  # A step that can be run from here (`FlowRuns.play/2`: one that reaches
  # outside, or the Upstream) has a Play button over its top right corner,
  # beside the node's button rather than in it: a button holds no other.
  # Every step has the box, so the node's element stays the same when its
  # button comes or goes; the box is laid out as the node alone would be,
  # and is what dims while the node is moved (`FlowCanvas`).
  defp flow_node(%{node: %{kind: :step, lanes: []}} = assigns) do
    assigns = assign(assigns, :play, FlowRuns.play(Map.get(assigns.ctx, :runs), assigns.node))

    ~H"""
    <div
      id={"#{@ctx.id}-node-#{@node.path}-box"}
      data-palette-scope={node_ref(@node)}
      class="alternera-flow-node-box"
    >
      <.step_node node={@node} ctx={@ctx} play?={@play != nil} />
      <FlowRuns.play_button
        :if={@play}
        id={"#{@ctx.id}-node-#{@node.path}-play"}
        play={@play}
        target={@ctx.target}
        class="absolute right-1 top-1"
      />
    </div>
    <%= if @node.continue? and @inner != [] do %>
      <div class="alternera-flow-arrow" aria-hidden="true"></div>
      <.flow_frame frame={hd(@inner)} inner={tl(@inner)} ctx={@ctx} />
    <% end %>
    """
  end

  defp flow_node(assigns) do
    branches = Enum.count(assigns.node.lanes, &(&1[:branch] != nil))

    assigns =
      assign(assigns,
        branches: branches,
        movable_branches?: branches > 1 and draggable?(assigns.node, assigns.ctx)
      )

    ~H"""
    <div
      id={"#{@ctx.id}-node-#{@node.path}"}
      class={[
        "alternera-flow-container",
        @node.pivot? && "alternera-flow-node-pivot",
        @node.disabled? && "alternera-flow-node-inactive",
        idle?(@node, @ctx) && "alternera-flow-node-idle",
        editing_accent(@node, @ctx),
        unsaveable?(@node, @ctx) && "alternera-flow-node-unsaveable",
        tested?(@node, @ctx) && "alternera-flow-node-tested"
      ]}
      data-diff={diff_mark(@node, @ctx)}
    >
      <.editing_badges node={@node} ctx={@ctx} />
      <.save_errors_pill node={@node} ctx={@ctx} />
      <button
        type="button"
        data-flow-node={@node.path}
        data-palette-label={step_palette_label(@node)}
        data-place={"step:#{@node.id}"}
        data-flow-draggable={draggable?(@node, @ctx) && "true"}
        class="alternera-flow-container-head"
        title={@node.description}
      >
        <span class="alternera-flow-node-name">{@node.name}</span>
        <span class="alternera-flow-node-id">{@node.id}</span>
        <span :if={@node.summary} class="alternera-flow-node-summary">· {@node.summary}</span>
        <FlowHistoryPanel.diff_badge :if={diff_mark(@node, @ctx)} mark={diff_mark(@node, @ctx)} />
        <.outcome_pill outcome={outcome(@node, @ctx)} />
        <span :if={@node.note} class="alternera-pill alternera-pill-gray">{@node.note}</span>
        <.context_chips node={@node} ctx={@ctx} />
        <.node_inputs node={@node} ctx={@ctx} />
        <.test_facts path={@node.path} ctx={@ctx} />
      </button>
      <div class="alternera-flow-lanes">
        <div
          :for={lane <- @node.lanes}
          class="alternera-flow-lane"
          data-flow-branch-of={@movable_branches? && lane[:branch] && @node.path}
          data-branch={@movable_branches? && lane[:branch]}
        >
          <%= if @movable_branches? and lane[:branch] do %>
            <%!-- Edit mode: a branch's place among the branches, which
                 decides which one runs. Drag the handle onto another
                 branch (`FlowCanvas`), or step it with the arrows. --%>
            <div class="flex max-w-[16rem] items-center gap-1">
              <span
                class="alternera-flow-branch-handle"
                data-flow-branch-handle
                title="Drag onto another branch to move this one there"
                aria-hidden="true"
              >
                <.icon name="hero-bars-2" class="h-3 w-3" />
              </span>
              <span class="alternera-flow-lane-label" title={lane.title}>{lane.label}</span>
              <button
                type="button"
                id={"#{@ctx.id}-branch-#{@node.path}-#{lane.branch}-earlier"}
                class="alternera-flow-branch-arrow"
                phx-click="flow_move_branch"
                phx-value-path={@node.path}
                phx-value-from={lane.branch}
                phx-value-to={lane.branch - 1}
                phx-target={@ctx.target}
                disabled={lane.branch == 0}
                aria-label={"Move branch #{lane.branch + 1} of #{@node.id} earlier"}
                title="Earlier: tried before the one above"
              >
                <.icon name="hero-arrow-up" class="h-3 w-3" />
              </button>
              <button
                type="button"
                id={"#{@ctx.id}-branch-#{@node.path}-#{lane.branch}-later"}
                class="alternera-flow-branch-arrow"
                phx-click="flow_move_branch"
                phx-value-path={@node.path}
                phx-value-from={lane.branch}
                phx-value-to={lane.branch + 1}
                phx-target={@ctx.target}
                disabled={lane.branch == @branches - 1}
                aria-label={"Move branch #{lane.branch + 1} of #{@node.id} later"}
                title="Later: tried after the one below"
              >
                <.icon name="hero-arrow-down" class="h-3 w-3" />
              </button>
            </div>
          <% else %>
            <div class="alternera-flow-lane-label" title={lane.title}>{lane.label}</div>
          <% end %>
          <.flow_seq
            nodes={lane.nodes}
            list={lane.list}
            pivot_list?={lane.pivot_list?}
            where={"#{@node.id}, #{lane.label}"}
            inner={@inner}
            ctx={@ctx}
          />
        </div>
      </div>
    </div>
    """
  end

  attr :node, :map, required: true
  attr :ctx, :map, required: true
  attr :play?, :boolean, default: false, doc: "leaves room for the Play button"

  # A step's node: a button that picks it.
  defp step_node(assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@ctx.id}-node-#{@node.path}"}
      data-flow-node={@node.path}
      data-palette-label={step_palette_label(@node)}
      data-place={"step:#{@node.id}"}
      data-flow-draggable={draggable?(@node, @ctx) && "true"}
      class={[
        "alternera-flow-node",
        @node.pivot? && "alternera-flow-node-pivot",
        @node.note && "alternera-flow-node-inactive",
        idle?(@node, @ctx) && "alternera-flow-node-idle",
        editing_accent(@node, @ctx),
        unsaveable?(@node, @ctx) && "alternera-flow-node-unsaveable",
        tested?(@node, @ctx) && "alternera-flow-node-tested",
        @play? && "pr-7"
      ]}
      data-diff={diff_mark(@node, @ctx)}
      data-alert-lit={MapSet.member?(@ctx.alert_lit, @node.id) && "true"}
      title={@node.description || @node.summary}
    >
      <span
        :if={mark = Map.get(@ctx.alert_marks, @node.id)}
        id={"#{@ctx.id}-node-#{@node.path}-alert-mark"}
        class="alternera-flow-alert-mark"
        data-open={mark == "Open" && "true"}
      >
        {mark}
      </span>
      <.editing_badges node={@node} ctx={@ctx} />
      <.save_errors_pill node={@node} ctx={@ctx} />
      <FlowHistoryPanel.diff_badge
        :if={diff_mark(@node, @ctx)}
        mark={diff_mark(@node, @ctx)}
        class="self-start"
      />
      <.outcome_pill
        outcome={outcome(@node, @ctx)}
        call_us={call_us(@node, @ctx)}
        call_title={call_title(@node)}
      />
      <span class="alternera-flow-node-name">{@node.name}</span>
      <span class="alternera-flow-node-id">{@node.id}</span>
      <span :if={@node.summary} class="alternera-flow-node-summary">{summary(
        @node,
        @ctx.called,
        @ctx.script_called
      )}</span>
      <.alternera_badge
        :if={@node.pair}
        id={"#{@ctx.id}-pair-#{@node.path}"}
        color="indigo"
        title={pair_title(@node.pair)}
        class="mt-1 self-start font-mono"
      >
        {@node.pair.id}
      </.alternera_badge>
      <span :if={@node.note} class="alternera-pill alternera-pill-gray mt-1 self-start">{@node.note}</span>
      <.context_chips node={@node} ctx={@ctx} />
      <.output_chips node={@node} ctx={@ctx} />
      <.node_inputs node={@node} ctx={@ctx} />
      <.test_facts path={@node.path} ctx={@ctx} />
    </button>
    """
  end

  attr :node, :map, required: true
  attr :ctx, :map, required: true

  # The context a node uses itself (`FlowGraph`'s `context`), the arrow and
  # the name saying which way so the colour need not. Spans, so a click
  # falls through to the node. A node shows at most `@context_chips`; the
  # box's title has them all. During a dry run a chip also shows the value
  # (`FlowContextValues`, masked for the viewer), whole in its title; a step
  # that did not run has no entry and its chips stay as they are.
  defp context_chips(assigns) do
    chips =
      context_uses(assigns.node.context, Map.get(assigns.ctx.context_values, assigns.node.path))

    assigns =
      assign(assigns,
        box: "#{assigns.ctx.id}-node-#{assigns.node.path}-context",
        chips: chips,
        shown: Enum.take(chips, @context_chips),
        more: length(chips) - @context_chips
      )

    ~H"""
    <span
      :if={@chips != []}
      id={@box}
      class="alternera-flow-context"
      title={Enum.map_join(@chips, "\n", & &1.title)}
    >
      <span
        :for={chip <- @shown}
        id={"#{@box}-#{chip.id}"}
        class={[
          "alternera-pill alternera-flow-name-pill font-mono",
          chip.value && "alternera-flow-name-pill-valued",
          chip.colour
        ]}
        title={chip.title}
      >
        {chip.text}
        <span :if={chip.value} id={"#{@box}-#{chip.id}-value"} class="alternera-flow-chip-value">
          = {chip.value}
        </span>
      </span>
      <span :if={@more > 0} id={"#{@box}-more"} class="alternera-flow-node-id">+{@more}</span>
    </span>
    """
  end

  attr :node, :map, required: true
  attr :ctx, :map, required: true

  # What a Call, For each or Script step passed in the dry run
  # (`FlowCallInputs`, masked for the viewer; a Script's are its last
  # call's), drawn as the context chips are: spans, so a
  # click falls through to the node, each value whole in its title. There
  # whether the step is selected or not, and whatever Inline diff says.
  defp node_inputs(assigns) do
    assigns =
      assign(assigns,
        box: "#{assigns.ctx.id}-node-#{assigns.node.path}-inputs",
        entry: Map.get(assigns.ctx.call_inputs, assigns.node.path)
      )

    ~H"""
    <span :if={@entry} id={@box} class="alternera-flow-context">
      <span :if={@entry.inputs != [] and !@entry.calls} class="alternera-flow-node-id">Inputs</span>
      <span
        :if={@entry.calls}
        id={"#{@box}-call-count"}
        class="alternera-flow-node-id"
        title="pipeline.call: the inputs shown are the last call's"
      >
        {calls_text(@entry.calls.count)}
      </span>
      <span
        :if={@entry.calls && @entry.calls.pipeline}
        id={"#{@box}-call-pipeline"}
        class="alternera-flow-node-id"
        title={"The last call went to #{@entry.calls.pipeline}"}
      >
        last: {@entry.calls.pipeline}
      </span>
      <span :if={@entry.items} id={"#{@box}-items"} class="alternera-flow-node-id">
        {items_text(@entry.items)}
      </span>
      <span
        :for={input <- @entry.inputs}
        id={"#{@box}-#{input.name}"}
        class="alternera-pill alternera-flow-name-pill alternera-flow-name-pill-valued alternera-pill-gray font-mono"
        title={input.title}
      >
        {input.name}
        <span class="alternera-flow-chip-value">= {input.text}</span>
      </span>
      <span
        :if={@entry.more > 0}
        id={"#{@box}-more"}
        class="alternera-flow-node-id"
        title={@entry.more_title}
      >
        +{@entry.more} more
      </span>
    </span>
    """
  end

  attr :node, :map, required: true
  attr :ctx, :map, required: true

  # The named values a step hands to the steps after it (`FlowGraph`'s
  # `output_keys`: a Script's declared outputs), drawn as the inputs are:
  # spans, so a click falls through to the node. At most
  # `@context_chips`, the rest counted; the box's title has them all.
  defp output_chips(assigns) do
    keys = Map.get(assigns.node, :output_keys, [])

    assigns =
      assign(assigns,
        box: "#{assigns.ctx.id}-node-#{assigns.node.path}-outputs",
        keys: keys,
        shown: Enum.take(keys, @context_chips),
        more: length(keys) - @context_chips
      )

    ~H"""
    <span
      :if={@keys != []}
      id={@box}
      class="alternera-flow-context"
      title={Enum.map_join(@keys, "\n", &"steps.#{@node.id}.#{&1.output}.#{&1.key}")}
    >
      <span class="alternera-flow-node-id">Outputs</span>
      <span
        :for={entry <- @shown}
        id={"#{@box}-#{entry.output}-#{entry.key}"}
        class="alternera-pill alternera-flow-name-pill alternera-pill-gray font-mono"
        title={"steps.#{@node.id}.#{entry.output}.#{entry.key}"}
      >
        {entry.key}
      </span>
      <span :if={@more > 0} id={"#{@box}-more"} class="alternera-flow-node-id">+{@more}</span>
    </span>
    """
  end

  defp items_text(1), do: "1 item"
  defp items_text(items), do: "#{items} items"

  defp calls_text(1), do: "1 call"
  defp calls_text(calls), do: "#{calls} calls"

  defp context_uses(%{reads: reads, writes: writes, whole?: whole?}, entry) do
    written =
      for name <- writes do
        %{
          id: "write-#{name}",
          text: "→ #{name}",
          title: "Writes context #{name}",
          colour: "alternera-pill-purple",
          value: nil
        }
        |> with_value(entry && Map.get(entry.wrote, name))
      end

    whole =
      if whole? do
        [
          %{
            id: "whole",
            text: "← context",
            title: "Reads the whole context",
            colour: "alternera-pill-gray",
            value: nil
          }
        ]
      else
        []
      end

    read =
      for name <- reads do
        %{
          id: "read-#{name}",
          text: "← #{name}",
          title: "Reads context #{name}",
          colour: "alternera-pill-gray",
          value: nil
        }
        |> with_read_value(entry, name)
      end

    written ++ whole ++ read
  end

  defp with_read_value(chip, nil, _name), do: chip

  defp with_read_value(chip, %{saw: saw}, name) do
    case Map.get(saw, name) do
      nil -> %{chip | title: chip.title <> " (not set in this run)"}
      value -> with_value(chip, value)
    end
  end

  defp with_value(chip, nil), do: chip

  defp with_value(chip, value),
    do: %{chip | title: "#{chip.title} = #{value}", value: cut_context_value(value)}

  defp cut_context_value(value) do
    case String.slice(value, 0, @context_value_graphemes + 1) do
      ^value -> value
      _longer -> String.slice(value, 0, @context_value_graphemes) <> "…"
    end
  end

  attr :node, :map, required: true
  attr :ctx, :map, required: true

  # A Script's summary and the pipelines it calls, each a link to its flow
  # while it exists. Each callee has a line of its own, and wraps rather
  # than being cut: in the two-line summary every callee after the first was
  # cut off, and callees often differ only at the end of their names. A
  # long list is held at a height with Show more (`ClampBox`).
  defp script_callees(assigns) do
    ~H"""
    <span :if={@node.summary} class="alternera-flow-node-summary">{@node.summary}</span>
    <ClampBox.clamp_box
      id={"#{@ctx.id}-script-callees-#{@node.path}-clamp"}
      label={"Pipelines #{@node.id} calls"}
    >
      <span
        id={"#{@ctx.id}-script-callees-#{@node.path}"}
        class="alternera-flow-node-callees"
        title={"Calls " <> Enum.map_join(@node.script_calls, ", ", &script_callee_name(@ctx.script_called, &1))}
      >
        <%= for {target, index} <- Enum.with_index(@node.script_calls) do %>
          <%= if callee = @ctx.script_called[target] do %>
            <.link
              id={"#{@ctx.id}-script-callee-#{@node.path}-#{index}"}
              navigate={flow_path(callee.id, @ctx.link_exchange, @ctx.view)}
              data-workbench-open={workbench_key(callee.id, @ctx.link_exchange, @ctx.view)}
              class="font-medium text-blue-600 hover:underline dark:text-blue-400"
              title={"Open the flow of " <> callee.name}
            >
              ↳ {callee.name}
            </.link>
          <% else %>
            <span class="font-mono">↳ {target}</span>
          <% end %>
        <% end %>
      </span>
    </ClampBox.clamp_box>
    """
  end

  attr :node, :map, required: true
  attr :ctx, :map, required: true
  attr :open, :boolean, required: true
  attr :class, :any, default: nil

  # Opens or closes one Call step's callee in place, whatever the Called
  # pipelines switch says for the others (`FlowState.toggle_call/2`).
  # `FlowCanvas` leaves a click on it to LiveView: it does not pick the
  # step.
  defp call_toggle(assigns) do
    ~H"""
    <%!-- Open: a labelled Hide, as a drawn wrapper's frame has. --%>
    <button
      :if={@open}
      type="button"
      id={"#{@ctx.id}-call-toggle-#{@node.path}"}
      class={["alternera-btn alternera-btn-outline alternera-btn-xs m-1 self-center", @class]}
      data-flow-call-toggle
      phx-click="toggle_call"
      phx-value-path={@node.path}
      phx-target={@ctx.target}
      aria-expanded="true"
      title="Hide the called pipeline"
    >
      <.icon name="hero-eye-slash" class="w-3.5 h-3.5 mr-1" /> Hide
    </button>
    <button
      :if={not @open}
      type="button"
      id={"#{@ctx.id}-call-toggle-#{@node.path}"}
      class={["alternera-icon-btn p-0.5", @class]}
      data-flow-call-toggle
      phx-click="toggle_call"
      phx-value-path={@node.path}
      phx-target={@ctx.target}
      aria-expanded="false"
      aria-label="Show the called pipeline inline"
      title="Show the called pipeline inline"
    >
      <.icon name="hero-arrows-pointing-out" class="w-3.5 h-3.5" />
    </button>
    """
  end

  # What the test says of a node (`FlowTestFacts`), at its bottom.
  attr :path, :string, required: true
  attr :ctx, :map, required: true

  defp test_facts(assigns) do
    assigns = assign(assigns, :facts, Map.get(assigns.ctx.test_facts, assigns.path, []))

    ~H"""
    <span :if={@facts != []} id={"#{@ctx.id}-facts-#{@path}"} class="alternera-flow-facts">
      <span
        :for={fact <- @facts}
        class={["alternera-pill alternera-flow-fact", fact_colour(fact)]}
        data-tone={fact.tone}
        data-kind={fact.kind}
      >
        <.icon name={fact_icon(fact)} class="h-3 w-3 flex-none" />
        <span class="truncate">{fact.text}</span>
      </span>
    </span>
    """
  end

  # A mock is purple, the colour of the band on a node the test touches
  # (`alternera-flow-node-tested`); an assertion's outcome is the
  # colour-blind-safe pair, sky passed and orange failed, grey before a run.
  defp fact_colour(%{kind: :mock}), do: "alternera-pill-purple"
  defp fact_colour(%{tone: :pass}), do: "alternera-pill-sky"
  defp fact_colour(%{tone: :fail}), do: "alternera-pill-orange"
  defp fact_colour(_fact), do: "alternera-pill-gray"

  defp fact_icon(%{kind: :mock}), do: "hero-beaker"
  defp fact_icon(%{tone: :pass}), do: "hero-check-circle"
  defp fact_icon(%{tone: :fail}), do: "hero-x-circle"
  defp fact_icon(%{kind: :spy}), do: "hero-eye"
  defp fact_icon(_fact), do: "hero-clipboard-document-check"

  # The band on a node the test picked mocks or asserts on (the outline on
  # the Response end, which holds the test's own assertions).
  defp tested?(node, ctx), do: Map.has_key?(ctx.test_facts, node.path)

  # The flow's Request and Response ends: a click shows what the preview
  # exchange received and sent.
  attr :side, :string, required: true
  attr :ctx, :map, required: true

  defp terminal(assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@ctx.id}-node-#{@side}"}
      data-flow-node={@side}
      class={[
        "alternera-flow-terminal",
        tested?(%{path: @side}, @ctx) && "alternera-flow-terminal-tested"
      ]}
      title={
        if @side == "request",
          do: "What the client sent, on the preview exchange",
          else: "What went back to the client, on the preview exchange"
      }
    >
      <%!-- The end's name, with the method the client sent, or the status
           it gets and a test's
           outcome; over the pill, as a caption, who made the request
           and when, or the exchange's response time and the dry run's
           pipeline time (`FlowTimings`). --%>
      {terminal_name(@side, @ctx.private?)}
      <%!-- A private pipeline's Call in: how many parameters it takes. --%>
      <span
        :if={@side == "request" and @ctx.private?}
        id={"#{@ctx.id}-call-params"}
        class="alternera-pill alternera-pill-indigo"
      >
        {params_label(@ctx.call_params)}
      </span>
      <HttpExchangeComponents.method_badge
        :if={
          (@side == "request" and not @ctx.private? and is_nil(@ctx.test_method) and @ctx.timings) &&
            @ctx.timings.method
        }
        method={@ctx.preview_method || @ctx.timings.method}
      />
      <HttpExchangeComponents.status_badge
        :if={(@side == "response" and @ctx.timings) && @ctx.timings.status}
        id={"#{@ctx.id}-response-status"}
        status_code={@ctx.timings.status}
      />
      <%!-- The way out through the pipelines around this one failed: the
           status is the error's answer, and the badge says why. --%>
      <.alternera_badge
        :if={(@side == "response" and @ctx.timings) && @ctx.timings.way_out_error}
        id={"#{@ctx.id}-response-way-out-error"}
        color="orange"
        variant="small"
        title={@ctx.timings.way_out_error}
      >
        failed on the way out
      </.alternera_badge>
      <.alternera_badge
        :if={(@side == "response" and @ctx.timings) && @ctx.timings.recorded_answer?}
        id={"#{@ctx.id}-response-recorded"}
        color="gray"
        variant="small"
        title="A dry run calls nothing: this is the response the exchange recorded."
      >
        recorded
      </.alternera_badge>
      <%!-- Tests: the test's method, in place of the previewed exchange's,
           and how its run ended. --%>
      <.alternera_badge
        :if={@side == "request" and @ctx.preview_edited?}
        id={"#{@ctx.id}-request-edited"}
        color="amber"
        variant="small"
      >
        edited
      </.alternera_badge>
      <span :if={@side == "request" and @ctx.test_method} id={"#{@ctx.id}-test-method"}>
        <HttpExchangeComponents.method_badge method={@ctx.test_method} />
      </span>
      <span
        :if={@side == "response" and @ctx.test_result}
        id={"#{@ctx.id}-test-outcome"}
        data-outcome={@ctx.test_result.outcome}
        title={FlowTestFacts.held(@ctx.test_result)}
        class={["alternera-pill", TestsPanel.outcome_pill(@ctx.test_result.outcome)]}
      >
        {TestsPanel.outcome_label(@ctx.test_result.outcome)}
      </span>
      <span
        :if={
          (@side == "request" and @ctx.timings) &&
            (@ctx.timings.user || @ctx.timings.client_ip || @ctx.timings.requested_at)
        }
        id={"#{@ctx.id}-request-facts"}
        class="alternera-flow-terminal-caption"
      >
        <span
          :if={@ctx.timings.user || @ctx.timings.client_ip}
          title={
            if(@ctx.timings.user,
              do: "The client who made it",
              else: "The client's address: no client"
            )
          }
        >
          {@ctx.timings.user || @ctx.timings.client_ip}
        </span>
        <span :if={(@ctx.timings.user || @ctx.timings.client_ip) && @ctx.timings.requested_at}>·</span>
        <span
          :if={@ctx.timings.requested_at}
          class="tabular-nums"
          title={LastMatch.absolute_time(@ctx.timings.requested_at, @ctx.current_user)}
        >
          {LastMatch.relative_time(@ctx.timings.requested_at)}
        </span>
      </span>
      <span
        :if={(@side == "response" and @ctx.timings) && @ctx.timings.response_us}
        id={"#{@ctx.id}-response-times"}
        class="alternera-flow-terminal-caption"
      >
        <span
          class="tabular-nums text-purple-700 dark:text-purple-400"
          title="Response time, as the exchange recorded it"
        >
          {format_us(@ctx.timings.response_us)}
        </span>
        <span :if={@ctx.timings.pipeline_us}>·</span>
        <span
          :if={@ctx.timings.pipeline_us}
          class="tabular-nums"
          title="This pipeline's time on the exchange: matching and every step"
        >
          {format_us(@ctx.timings.pipeline_us)}
        </span>
      </span>
      <%!-- Tests: the test's own assertions, as pills under the end. --%>
      <span :if={@side == "response"} class="alternera-flow-terminal-facts">
        <.test_facts path="response" ctx={@ctx} />
      </span>
    </button>
    """
  end

  attr :id, :string, required: true
  attr :flow, :map, required: true
  attr :target, :any, required: true
  attr :current_user, :any, required: true

  defp terminal_details(assigns) do
    ~H"""
    <aside id={"#{@id}-details"} class="alternera-flow-details" aria-label="Exchange details">
      <div class="flex items-start gap-2 border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="min-w-0 flex-1">
          <h2 class="text-base font-semibold text-gray-900 dark:text-white">
            {terminal_name(to_string(@flow.selected.side), FlowState.private?(@flow))}
          </h2>
          <p class="text-xs text-gray-500 dark:text-gray-400">
            {if @flow.selected.side == :request,
              do: "What the client sent, and what went on to the upstream.",
              else: "What came back, and what went to the client."}
          </p>
        </div>
        <.help_link topic={:pipeline_flow} />
        <button
          type="button"
          id={"#{@id}-details-close"}
          phx-click="close_node"
          phx-target={@target}
          class="alternera-icon-btn shrink-0"
          aria-label="Close the details"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>
      </div>
      <div class="min-h-0 flex-1 space-y-3 overflow-y-auto px-4 py-3">
        <%= case @flow.preview do %>
          <% %{} = preview -> %>
            <.preview_exchange_line
              id={@id}
              preview={preview}
              flow={@flow}
              target={@target || "##{@id}"}
            />
            <FlowRequestForm.section
              :if={@flow.selected.side == :request and is_map(Map.get(preview, :request_base))}
              id={@id}
              preview={preview}
              target={@target || "##{@id}"}
            />
            <.flow_inputs
              :if={@flow.selected.side == :request and Map.has_key?(preview, :setup)}
              id={@id}
              flow={@flow}
              current_user={@current_user}
              target={@target || "##{@id}"}
            />
            <.flow_outputs :if={@flow.selected.side == :response} id={@id} preview={preview} />
            <.timing_section :if={@flow.selected.side == :response} id={@id} flow={@flow} />
            <%!-- Preview's Response: the editor's preview of the whole
                 pipeline on the exchange, its full change list
                 (`PreviewPanel.panel/1`); Refresh runs it again. --%>
            <%= if @flow.selected.side == :response and @flow.details_tab in [:configuration, :executions] do %>
              <%= case Map.get(preview, :dry) do %>
                <% {:ok, _result} = dry -> %>
                  <section id={"#{@id}-pipeline-changes"}>
                    <h3 class="alternera-flow-details-heading">What the pipeline changed</h3>
                    <PreviewPanel.panel
                      exchange_id={preview.exchange_id}
                      preview={dry}
                      current_user={@current_user}
                      target={@target || "##{@id}"}
                      dom_prefix={"#{@id}-pipeline-changes-"}
                      sampling={preview.edit.sampling}
                      full_body={preview.full_ran?}
                    />
                  </section>
                <% _none -> %>
              <% end %>
            <% end %>
            <%!-- With the draft's answer above, the recording is the
                 exchange as it went through, which no edit changes:
                 labelled so and folded, so it is not read as this
                 draft's (a 500 above, the recorded 200 here). --%>
            <%= if draft_response?(@flow, preview) do %>
              <button
                type="button"
                id={"#{@id}-recorded-toggle"}
                phx-click={
                  JS.toggle(to: "##{@id}-recorded")
                  |> JS.toggle_attribute({"data-open", "true"}, to: "##{@id}-recorded-chevron")
                  |> JS.toggle_attribute({"aria-expanded", "true", "false"},
                    to: "##{@id}-recorded-toggle"
                  )
                }
                aria-expanded="false"
                class="alternera-flow-details-heading mt-4 flex items-center gap-1"
                aria-controls={"#{@id}-recorded"}
              >
                <.disclosure_chevron id={"#{@id}-recorded-chevron"} size={:sm} spin={false} />
                Recorded response
              </button>
              <p class="text-xs text-gray-500 dark:text-gray-400">
                What came back when the exchange went through, before this draft.
              </p>
              <div id={"#{@id}-recorded"} class="hidden">
                <.live_component
                  module={AlterneraWeb.PipelinesLive.FlowExchangeDetails}
                  id={"#{@id}-exchange"}
                  exchange_id={preview.exchange_id}
                  side={@flow.selected.side}
                  tenant_id={@flow.tenant_id}
                  current_user={@current_user}
                />
              </div>
            <% else %>
              <h3 class="alternera-flow-details-heading mt-4">
                {if @flow.selected.side == :request, do: "The request", else: "The response"}
              </h3>
              <.live_component
                module={AlterneraWeb.PipelinesLive.FlowExchangeDetails}
                id={"#{@id}-exchange"}
                exchange_id={preview.exchange_id}
                side={@flow.selected.side}
                tenant_id={@flow.tenant_id}
                current_user={@current_user}
              />
            <% end %>
          <% _none -> %>
            <p id={"#{@id}-preview-none"} class="text-xs text-gray-500 dark:text-gray-400">
              No exchange to show. Connect an exchange in Executions, or send a request
              this pipeline matches: its last match in the day is used.
            </p>
        <% end %>
      </div>
    </aside>
    """
  end

  # Whether the Response end shows the draft's answer (the preview's dry
  # run, "What the pipeline changed"), which puts the recording second.
  defp draft_response?(%{selected: %{side: :response}, details_tab: tab}, preview)
       when tab in [:configuration, :executions],
       do: match?({:ok, _result}, Map.get(preview, :dry))

  defp draft_response?(_flow, _preview), do: false

  # Whether the ends' exchange line offers Connect on it: a writer, and
  # the exchange previewed (on any tab: the last match, the one opened, an
  # execution picked) not the connected one already. The click connects
  # the previewed exchange, read on the server (`flow_connect_previewed`).
  defp connectable?(%{can_write?: true, preview: %{exchange_id: previewed}} = flow, id)
       when is_binary(id),
       do: id == previewed and id != FlowState.linked_exchange_id(flow)

  defp connectable?(_flow, _id), do: false

  # The Request end: what goes into the pipeline on the preview exchange
  # besides the request, as the dry run takes it: the editor's Inputs
  # block (`PreviewPanel.inputs/1`), masked for the viewer, whose values,
  # parameters and context can be changed for the preview (`FlowInputs`).
  attr :id, :string, required: true
  attr :flow, :map, required: true
  attr :current_user, :any, required: true
  attr :target, :any, required: true

  defp flow_inputs(assigns) do
    inputs =
      FlowInputs.panel_inputs(
        assigns.flow,
        FlowState.preview_pipeline(assigns.flow),
        assigns.current_user
      )

    assigns = assign(assigns, :inputs, inputs)

    ~H"""
    <section id={"#{@id}-inputs"}>
      <h3 class="alternera-flow-details-heading">Into the pipeline</h3>
      <p
        :if={not FlowInputs.any?(@inputs)}
        id={"#{@id}-inputs-none"}
        class="text-xs text-gray-500 dark:text-gray-400"
      >
        Nothing besides the request: no parameters, no context, no variables recorded.
      </p>
      <PreviewPanel.inputs
        :if={FlowInputs.any?(@inputs)}
        inputs={@inputs}
        target={@target}
        dom_prefix={"#{@id}-"}
      />
    </section>
    """
  end

  # The Response end: what the dry run left in the pipeline's variables
  # (`Preview`'s `variables`, masked by the run).
  attr :id, :string, required: true
  attr :preview, :map, required: true

  defp flow_outputs(assigns) do
    written =
      case Map.get(assigns.preview, :dry) do
        {:ok, %{variables: %{vars: vars, written: %{vars: names}}}} ->
          for name <- names, do: {name, PreviewInputs.text(Map.get(vars, name))}

        _none ->
          []
      end

    assigns = assign(assigns, :written, written)

    ~H"""
    <section id={"#{@id}-outputs"} class="space-y-1">
      <h3 class="alternera-flow-details-heading">Out of the pipeline</h3>
      <p :if={@written == []} class="text-xs text-gray-500 dark:text-gray-400">
        The dry run wrote no variable.
      </p>
      <.alternera_detail_list :if={@written != []} layout="rows" size="xs">
        <:item :for={{name, text} <- @written} label={name} class="break-all font-mono">
          {text}
        </:item>
      </.alternera_detail_list>
    </section>
    """
  end

  # Which exchange the Preview and the Request and Response ends show, and
  # (given the flow and its target) Connect on it (`connectable?/2`).
  attr :id, :string, required: true
  attr :preview, :map, required: true
  attr :flow, :map, default: nil
  attr :target, :any, default: nil

  defp preview_exchange_line(assigns) do
    ~H"""
    <div
      class="flex flex-wrap items-center gap-2 text-xs text-gray-600 dark:text-gray-300"
      data-place-private
    >
      <span class="alternera-pill alternera-pill-gray">{preview_kind_label(@preview.kind)}</span>
      <span :if={exchange_label(@preview.exchange)} class="min-w-0 truncate font-mono">
        {exchange_label(@preview.exchange)}
      </span>
      <span :if={@preview.at}>{LastMatch.relative_time(@preview.at)}</span>
      <span class="ml-auto flex items-center gap-3">
        <button
          :if={@flow && @target && connectable?(@flow, @preview.exchange_id)}
          type="button"
          id={"#{@id}-preview-connect"}
          phx-click="flow_connect_previewed"
          phx-target={@target}
          title="Connect the pipeline to this exchange: a copy of it and its executions is kept, so previews still work after the traffic is deleted"
          class="text-blue-600 hover:underline dark:text-blue-400"
        >
          Connect
        </button>
        <.link
          navigate={"/search?" <> URI.encode_query(%{"exchange_id" => @preview.exchange_id})}
          data-workbench-open={"exchange:#{@preview.exchange_id}"}
          class="text-blue-600 hover:underline dark:text-blue-400"
        >
          Open exchange
        </.link>
      </span>
    </div>
    """
  end

  # A refused save's messages about one of a step's own fields
  # (`"id …"`), under that field, as a sentence.
  defp field_errors(flow, node, field, errors, prefix) do
    refused =
      case FlowEditing.field_refusal(flow, node.path, field) do
        %{message: message} -> [sentence(message)]
        nil -> []
      end

    refused ++ field_errors(errors, prefix)
  end

  # What a field shows: the value the draft refused while it is refused
  # (`FlowEditing.field_refusal/3`), else what the draft holds.
  defp field_value(flow, node, field, held) do
    case FlowEditing.field_refusal(flow, node.path, field) do
      %{value: typed} -> typed
      nil -> held
    end
  end

  defp sentence(message) do
    {first, rest} = String.split_at(message, 1)
    String.upcase(first) <> rest
  end

  defp field_errors(errors, prefix) do
    for message <- errors, String.starts_with?(message, prefix) do
      {first, rest} = String.split_at(message, 1)
      String.upcase(first) <> rest
    end
  end

  attr :id, :string, required: true
  attr :node, :map, required: true
  attr :called, :map, required: true
  attr :script_called, :map, required: true
  attr :target, :any, required: true
  attr :pipeline_id, :string, required: true, doc: "the pipeline the flow is of"
  attr :flow, :map, required: true, doc: "the `FlowState` the node is from"
  attr :current_user, :any, required: true
  attr :collab, :map, default: nil

  # The details of the node picked: what it is and where, Edit step, its
  # policy, and its settings one row each, a long or structured value in a
  # code block of its own (a script's source).
  defp node_details(assigns) do
    {rows, blocks} = settings_parts(assigns.node.settings)

    assigns =
      assign(assigns,
        rows: rows,
        blocks: blocks,
        position: FlowEditing.position(assigns.flow, assigns.node.path),
        removable?: FlowEditing.removable?(assigns.flow, assigns.node.path),
        in_response_cache?:
          assigns.node.pivot? and
            FlowEditing.response_cache_of(assigns.flow, assigns.node.path) != nil,
        save_errors: FlowEditing.save_errors(assigns.flow, assigns.node)
      )

    ~H"""
    <%!-- data-place: the ids the assistant's place names when the user is
         in here (assets/js/assistant_place.js). --%>
    <aside
      id={"#{@id}-details"}
      class="alternera-flow-details"
      aria-label="Step details"
      data-place={place_ids(@node, @pipeline_id)}
    >
      <%!-- What an agent changed here: its pill on the canvas says so. --%>
      <div :if={@collab} class="px-3 pb-2">
        <EditingPresence.node_mark_panel
          id={"#{@id}-mark-panel"}
          node={FlowState.mark_node(@node)}
          collab={@collab}
        />
      </div>
      <div class="border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="flex items-start gap-2">
          <div class="min-w-0 flex-1">
            <h2 class="text-base font-semibold text-gray-900 dark:text-white">{@node.name}</h2>
            <p class="truncate font-mono text-xs text-gray-500 dark:text-gray-400">{@node.id}</p>
          </div>
          <.help_link topic={:pipeline_flow_step} />
          <button
            type="button"
            id={"#{@id}-details-close"}
            phx-click="close_node"
            phx-target={@target}
            class="alternera-icon-btn shrink-0"
            aria-label="Close the step's details"
          >
            <.icon name="hero-x-mark" class="w-4 h-4" />
          </button>
        </div>
        <div class="mt-2 flex flex-wrap items-center gap-1.5">
          <span class="alternera-pill alternera-pill-gray">{section_label(@node.section)}</span>
          <span :if={@node.pivot?} class="alternera-pill alternera-pill-blue">Response source</span>
          <span :if={@node.note} class="alternera-pill alternera-pill-gray">{@node.note}</span>
          <%!-- Whether the step runs, as the editor's switch on a step:
               changed in edit mode, on this pipeline's steps; the step
               the response comes from always runs. --%>
          <label
            :if={@node.pipeline_id == @pipeline_id and not @node.pivot? and is_binary(@node.step_id)}
            class="ml-auto inline-flex items-center gap-1.5 text-xs text-gray-700 dark:text-gray-200"
          >
            <.switch_button
              id={"#{@id}-details-enabled"}
              checked={not @node.disabled?}
              disabled={not @flow.editing?}
              phx-click="flow_toggle_enabled"
              phx-value-path={@node.path}
              phx-value-enabled={to_string(not @node.disabled?)}
              phx-target={@target}
              aria-label="Run this step"
              title={if(@flow.editing?, do: nil, else: "Change it on Configuration")}
            /> Enabled
          </label>
          <span
            :if={@node.pipeline_id != @pipeline_id}
            class="truncate text-xs text-gray-500 dark:text-gray-400"
          >
            in {@node.pipeline_name}
          </span>
        </div>
        <%!-- Edit mode (`FlowEditing`): the keyboard's way to move a step,
             beside dragging it on the canvas, and Remove. The step the
             response comes from does not move, but Remove takes it out,
             so Implementation's picker can add another or own steps. --%>
        <div
          :if={@position || @removable?}
          id={"#{@id}-details-arrange"}
          class="mt-2 flex flex-wrap gap-1.5"
        >
          <button
            :if={@position}
            type="button"
            id={"#{@id}-details-move-earlier"}
            phx-click="flow_move_by"
            phx-value-path={@node.path}
            phx-value-step="-1"
            phx-target={@target}
            disabled={elem(@position, 0) == 0}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs"
          >
            <.icon name="hero-arrow-left" class="w-3.5 h-3.5 mr-1" /> Move earlier
          </button>
          <button
            :if={@position}
            type="button"
            id={"#{@id}-details-move-later"}
            phx-click="flow_move_by"
            phx-value-path={@node.path}
            phx-value-step="1"
            phx-target={@target}
            disabled={elem(@position, 0) == elem(@position, 1) - 1}
            class="alternera-btn alternera-btn-secondary alternera-btn-xs"
          >
            Move later <.icon name="hero-arrow-right" class="w-3.5 h-3.5 ml-1" />
          </button>
          <span class="flex-1"></span>
          <button
            :if={@removable?}
            type="button"
            id={"#{@id}-details-remove"}
            phx-click="flow_remove"
            phx-value-path={@node.path}
            phx-target={@target}
            data-confirm={
              cond do
                @node.kind == :step and @node.pivot? and @in_response_cache? ->
                  "Remove #{@node.name} and the response cache around it from the draft? Implementation's + then adds Continue, Upstream or the pipeline's own steps."

                @node.kind == :step and @node.pivot? ->
                  "Remove #{@node.name} from the draft? Implementation's + then adds Continue, Upstream or the pipeline's own steps."

                @node.kind == :step ->
                  "Remove this step from the draft?"

                true ->
                  "Remove this #{@node.name} and every step in it from the draft?"
              end
            }
            class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
          >
            <.icon name="hero-trash" class="w-3.5 h-3.5 mr-1" /> Remove
          </button>
        </div>
      </div>
      <div class="min-h-0 flex-1 space-y-4 overflow-y-auto px-4 py-3 text-sm">
        <%!-- Edit mode, on a node of this pipeline: its id and description
             are fields, each change a `set_node` on the draft
             (`FlowEditing.set_node/5`). Keyed by the step and the edit
             generation, so a Discard or a refused value redraws what the
             draft holds; the fields a value can be refused in carry the
             generation too, or the morph keeps the element with its text. --%>
        <form
          :if={FlowEditing.node_fields?(@flow, @node)}
          id={"#{@id}-node-fields-#{@flow.edit_gen}-#{@node.path}"}
          phx-change="flow_set_node"
          phx-target={@target}
          phx-submit="flow_noop"
          class="space-y-2"
        >
          <input type="hidden" name="path" value={@node.path} />
          <%!-- Sent as typed, so Save turns on at once; a refused id
               stays in the field with why under it. --%>
          <.input
            id={"#{@id}-node-step-id-#{@flow.edit_gen}"}
            name="step_id"
            label="Id"
            value={field_value(@flow, @node, "step_id", @node.step_id)}
            errors={field_errors(@flow, @node, "step_id", @save_errors, "id ")}
            phx-debounce="300"
            control_size="sm"
            class="mt-1 block w-full font-mono"
          />
          <.input
            id={"#{@id}-node-description"}
            type="textarea"
            name="description"
            label="Description"
            value={field_value(@flow, @node, "description", @node.description)}
            errors={field_errors(@flow, @node, "description", @save_errors, "description ")}
            phx-debounce="500"
            control_size="sm"
            rows="2"
            class="mt-1 block w-full"
          />
        </form>
        <p
          :if={@node.description && not FlowEditing.node_fields?(@flow, @node)}
          class="whitespace-pre-line text-gray-700 dark:text-gray-200"
        >
          {@node.description}
        </p>
        <p :if={@node.summary} class="text-gray-700 dark:text-gray-200">
          {summary(@node, @called, @script_called)}
        </p>
        <p :if={@node.pair} id={"#{@id}-details-pair"} class="text-gray-700 dark:text-gray-200">
          <.alternera_badge color="indigo" class="font-mono">{@node.pair.id}</.alternera_badge>
          {pair_text(@node, @flow.flow)}
        </p>
        <.alternera_detail_list :if={@node.calls} layout="rows" size="xs">
          <:item label="Calls">
            <%= if name = @called[@node.calls] do %>
              <.link
                navigate={flow_path(@node.calls, FlowState.link_exchange(@flow), @flow.details_tab)}
                data-workbench-open={
                  workbench_key(@node.calls, FlowState.link_exchange(@flow), @flow.details_tab)
                }
                class="text-blue-600 hover:underline dark:text-blue-400"
              >
                {name}
              </.link>
            <% else %>
              <span class="font-mono">{@node.calls}</span> (not found)
            <% end %>
          </:item>
        </.alternera_detail_list>
        <.alternera_detail_list :if={@node.script_calls != []} layout="rows" size="xs">
          <:item :for={target <- @node.script_calls} label="Calls">
            <%= if callee = @script_called[target] do %>
              <.link
                navigate={flow_path(callee.id, FlowState.link_exchange(@flow), @flow.details_tab)}
                data-workbench-open={
                  workbench_key(callee.id, FlowState.link_exchange(@flow), @flow.details_tab)
                }
                class="text-blue-600 hover:underline dark:text-blue-400"
              >
                {callee.name}
              </.link>
            <% else %>
              <span class="font-mono">{target}</span> (not found)
            <% end %>
          </:item>
        </.alternera_detail_list>

        <%!-- A refused save's messages about a branch, a catch or a
             cache: in front of the parts they are about. A step's are in
             its Configuration (`FlowStepEditor`). --%>
        <StepFields.step_errors
          :if={@node.kind != :step}
          id={"#{@id}-details-save-errors"}
          errors={Enum.reject(@save_errors, &String.starts_with?(&1, ["id ", "description "]))}
        />
        <%!-- Edit mode: a choice's branches, a try's catches, a cache's
               settings (`FlowContainerPanel`, inside `FlowContainerEditor`,
               which reads the names its fields suggest). --%>
        <.live_component
          :if={
            @node.kind in [:choice, :try, :cache, :throttle, :circuit_breaker] and
              FlowEditing.node_fields?(@flow, @node)
          }
          module={AlterneraWeb.PipelinesLive.FlowContainerEditor}
          id={"#{@id}-container-editor"}
          flow_id={@id}
          node={@node}
          flow={@flow}
          target={@target}
          current_user={@current_user}
        />
        <section :if={
          @node.lanes != [] and
            not (@node.kind in [:choice, :try, :cache, :throttle, :circuit_breaker] and
                   FlowEditing.node_fields?(@flow, @node))
        }>
          <h3 class="alternera-flow-details-heading">
            {if @node.kind == :choice, do: "Branches", else: "Lanes"}
          </h3>
          <ol class="space-y-1.5">
            <li
              :for={lane <- @node.lanes}
              class="rounded border border-gray-200 px-2.5 py-1.5 dark:border-gray-700"
            >
              <div class="flex items-baseline justify-between gap-2">
                <span class="break-words text-xs font-medium text-gray-800 dark:text-gray-100">
                  {lane.title || lane.label}
                </span>
                <span class="shrink-0 text-xs text-gray-500 dark:text-gray-400">
                  {length(lane.nodes)} {if length(lane.nodes) == 1, do: "step", else: "steps"}
                </span>
              </div>
            </li>
          </ol>
        </section>

        <%!-- Edit mode: the step's error policy and timeout are fields,
               `set_node` as the id and description. --%>
        <section :if={@node.kind == :step and FlowEditing.node_fields?(@flow, @node)}>
          <h3 class="alternera-flow-details-heading">Policy</h3>
          <form
            id={"#{@id}-node-policy-#{@flow.edit_gen}-#{@node.path}"}
            phx-change="flow_set_node"
            phx-target={@target}
            phx-submit="flow_noop"
            class="grid grid-cols-2 gap-2"
          >
            <input type="hidden" name="path" value={@node.path} />
            <.input
              :if={ExchangePairs.on_error_offered?(@node.plugin, @node.on_error)}
              id={"#{@id}-node-on-error"}
              type="select"
              name="on_error"
              label="On failure"
              value={@node.on_error}
              errors={field_errors(@save_errors, "on_error ")}
              options={[
                {"on failure: fail", "fail"},
                {"on failure: go on", "continue"}
              ]}
              control_size="sm"
              class="mt-1 block w-full"
            />
            <.input
              id={"#{@id}-node-timeout-#{@flow.edit_gen}"}
              type="number"
              name="timeout_ms"
              label="Timeout (ms)"
              value={field_value(@flow, @node, "timeout_ms", @node.timeout_ms)}
              errors={field_errors(@flow, @node, "timeout_ms", @save_errors, "timeout_ms ")}
              placeholder="10000 (default)"
              min="1"
              phx-debounce="300"
              control_size="sm"
              class="mt-1 block w-full"
            />
          </form>
        </section>
        <section :if={@node.kind == :step and not FlowEditing.node_fields?(@flow, @node)}>
          <h3 class="alternera-flow-details-heading">Policy</h3>
          <.alternera_detail_list layout="rows" size="xs">
            <:item label="On error">
              {if @node.on_error == "continue",
                do: "Continue: record it and go on",
                else: "Fail: the nearest try, else On error"}
            </:item>
            <:item label="Timeout">
              {if @node.timeout_ms, do: "#{@node.timeout_ms} ms", else: "10000 ms (default)"}
            </:item>
          </.alternera_detail_list>
        </section>

        <.live_component
          :if={@node.kind == :step}
          module={AlterneraWeb.PipelinesLive.FlowStepEditor}
          id={"#{@id}-step-editor"}
          node={@node}
          flow={@flow}
          can_write?={@flow.can_write?}
          current_user={@current_user}
          notify={@target}
        />
        <%!-- A step whose plugin is not installed has no editor: its
             settings as stored, one row each. --%>
        <section :if={@node.note == "not installed" and (@rows != [] or @blocks != [])}>
          <h3 class="alternera-flow-details-heading">Settings</h3>
          <.alternera_detail_list :if={@rows != []} layout="rows" size="xs">
            <:item :for={{label, value} <- @rows} label={label} class="break-all font-mono">
              {value}
            </:item>
          </.alternera_detail_list>
          <div :for={{{label, text}, index} <- Enum.with_index(@blocks)} class="mt-3">
            <div class="mb-1 text-xs font-medium text-gray-600 dark:text-gray-300">{label}</div>
            <.code_block
              id={"#{@id}-details-block-#{index}"}
              title={"Copy #{label}"}
              class="[&>pre]:max-h-96 [&>pre]:overflow-y-auto"
              phx-no-format
            >{text}</.code_block>
          </div>
        </section>

        <%!-- The live preview, last: what Preview shows of the node on
               its exchange, run again as the pipeline is changed. --%>
        <FlowRuns.controls
          id={@id}
          node={@node}
          flow={@flow}
          target={@target}
          current_user={@current_user}
        />
        <.live_result id={@id} node={@node} flow={@flow} current_user={@current_user} />
        <%!-- The exchange's own response, before the response steps: the
               body the Upstream got (its entry holds the head only), or
               the answer a response cache's hit gave. --%>
        <%= if own = FlowState.own_response(@flow, @node) do %>
          <section id={"#{@id}-own-response"}>
            <h3 class="alternera-flow-details-heading">
              {if own == :cache, do: "The answer it gave", else: "The body it sent"}
            </h3>
            <p class="mb-1 text-xs text-gray-500 dark:text-gray-400">
              {if own == :cache,
                do: "From the cache, before any step after it changed it.",
                else: "As the upstream sent it, before any step changed it."}
            </p>
            <.live_component
              module={AlterneraWeb.PipelinesLive.FlowExchangeDetails}
              id={"#{@id}-own-exchange"}
              exchange_id={@flow.preview.exchange_id}
              side={:response}
              own_response={own}
              tenant_id={@flow.tenant_id}
              current_user={@current_user}
            />
          </section>
        <% end %>
        <%!-- A response cache's entry under the key the run shown looked
               up, as the store holds it now. --%>
        <%= if cache = FlowState.cache_entry_target(@flow, @node) do %>
          <.live_component
            module={AlterneraWeb.PipelinesLive.FlowCacheEntry}
            id={"#{@id}-cache-entry"}
            tenant_id={@flow.tenant_id}
            target={cache}
          />
        <% end %>
        <%!-- A step of another pipeline (a wrapper's, a callee's): what
               the preview exchange recorded of it; the dry run is this
               pipeline's alone. --%>
        <.step_preview
          :if={@node.pipeline_id != @pipeline_id and is_map(@flow.preview)}
          id={@id}
          node={@node}
          flow={@flow}
          current_user={@current_user}
        />
        <.timing_section :if={timed?(@node, @pipeline_id)} id={@id} node={@node} flow={@flow} />
      </div>
    </aside>
    """
  end

  # What the editor's preview exchange recorded of the node: its outcome
  # in every phase, its calls and outputs, drawn as the executions draw a
  # step (`PipelineExecutionComponents.step_outcomes/1`), masked as there.
  # On a dry run a step that reaches outside shows what it used, as the
  # editor's preview shows it: the state badge and the saved output
  # (`PreviewPanel.step_output/1`), read-only.
  attr :id, :string, required: true
  attr :node, :map, required: true
  attr :flow, :map, required: true
  attr :current_user, :any, required: true

  defp step_preview(%{flow: %{preview: :none}} = assigns) do
    ~H"""
    <p id={"#{@id}-preview-none"} class="text-xs text-gray-500 dark:text-gray-400">
      No exchange to preview against. Connect an exchange in Executions, or send a request
      this pipeline matches: its last match in the day is used.
    </p>
    """
  end

  defp step_preview(assigns) do
    assigns = assign(assigns, :recorded, FlowState.recorded_steps(assigns.flow, assigns.node))

    ~H"""
    <div id={"#{@id}-preview"} class="space-y-3">
      <.preview_exchange_line id={@id} preview={@flow.preview} />
      <p id={"#{@id}-preview-kind"} class="text-xs text-gray-500 dark:text-gray-400">
        {preview_run_note(@flow, @node)}
      </p>
      <%= case @recorded do %>
        <% :no_run -> %>
          <p id={"#{@id}-preview-no-run"} class="text-xs text-gray-500 dark:text-gray-400">
            This exchange has no recorded run of {@node.pipeline_name}.
          </p>
        <% {:ran, :dry, []} when @node.pivot? -> %>
          <p id={"#{@id}-preview-pivot"} class="text-xs text-gray-500 dark:text-gray-400">
            A dry run does not call the upstream or the pipelines inside: it uses the
            recorded response. Click Response to see it.
          </p>
        <% {:ran, _execution, []} -> %>
          <p id={"#{@id}-preview-not-run"} class="text-xs text-gray-500 dark:text-gray-400">
            This step did not run on this exchange.
          </p>
        <% {:ran, run, steps} -> %>
          <%!-- A dry run's outcomes come masked (`PreviewPanel.run/5`); a
               recorded run's are masked here. --%>
          <%!-- On a dry run, a step that reaches outside shows what it
               used, as the editor's preview does; a recorded run made
               its calls. --%>
          <PipelineExecutionComponents.step_outcomes
            id={"#{@id}-preview-steps"}
            steps={steps}
            vars_scope={if run == :dry, do: nil, else: run.tenant_id}
            settings_tenant_id={@flow.tenant_id}
          >
            <:step_state :let={step} :if={run == :dry}>
              <PipelineExecutionComponents.output_state_badge
                id={"#{@id}-preview-state-#{step.step_id}"}
                saved={step.saved_output}
              />
            </:step_state>
            <:step_controls :let={step} :if={run == :dry}>
              <PreviewPanel.step_output
                step_id={step.step_id}
                saved={step.saved_output}
                viewer={%{current_user: @current_user}}
                dom_prefix={"#{@id}-preview-"}
              />
            </:step_controls>
          </PipelineExecutionComponents.step_outcomes>
          <%!-- The dry run's: what the step did to the exchange
               (`Preview`'s `:trace_steps`). --%>
          <FlowStepChanges.changes :if={run == :dry} id={"#{@id}-preview"} steps={steps} />
          <FlowStepChanges.upstream
            :if={run == :dry and @node.pivot? and match?(%{dry: {:ok, _}}, @flow.preview)}
            id={"#{@id}-preview"}
            result={elem(@flow.preview.dry, 1)}
          />
      <% end %>
    </div>
    """
  end

  # The step being edited (edit mode, its details open) and what it did on
  # the preview's exchange: the one result the canvas draws under a step.
  # History with something picked: its details and the revision's panel
  # share the column, a tab each; `revision_tab?` when the revision's
  # shows.
  defp history_tabs?(%{details_tab: :history, history: %{}, selected: %{}}), do: true
  defp history_tabs?(_state), do: false

  defp revision_tab?(state), do: history_tabs?(state) and state.history.panel == :revision

  # The pick's details show unless History's revision tab is on; the
  # revision's panel shows in History with nothing picked, or on its tab.
  defp selection_shown?(state),
    do:
      state.selected != nil and state.selected.kind != :test_end and
        not revision_tab?(state) and not execution_tab?(state) and
        not FlowState.pipeline_tab?(state)

  defp revision_panel?(%{details_tab: :history, history: %{}, selected: nil}), do: true
  defp revision_panel?(state), do: revision_tab?(state)

  # Executions with something selected, as History: the execution's panel
  # and the selection's details share the column, a tab each. Parallel draws
  # no selection, so no tabs there.
  # The wrappers drawn around the flow, the pipeline itself last.
  defp wrapper_frames(%{show_wrappers?: true, wrappers: [_ | _] = wrappers} = state) do
    shown = Enum.filter(wrappers, &FlowState.wrapper_shown?(state, to_string(&1.pipeline.id)))

    Enum.map(shown, &Map.put(&1, :target?, false)) ++
      [%{pipeline: state.pipeline, class: nil, scope: nil, flow: state.flow, target?: true}]
  end

  defp wrapper_frames(_state), do: []

  defp execution_tabs?(%{details_tab: :executions, executions: %{}, selected: %{}} = state),
    do: not FlowParallel.parallel?(state)

  defp execution_tabs?(_state), do: false

  # Whether the details column holds two tabs: History's, Executions',
  # Tests' or Configuration's.
  # Tests with no test shown: Parallel and Text lay out a test there, so
  # they have nothing to show and are disabled. The buttons sit in the
  # hook's `phx-update="ignore"` controls, so the first render sets
  # `disabled` and after that the root's `data-layouts-off` says it
  # (`FlowCanvas` applyOrientation).
  defp no_test_shown?(state),
    do: state.details_tab == :tests and FlowTestEditing.shown(state) == nil

  # The layout the Parallel and Text buttons mark: in Tests, the test's own.
  defp marked_layout(%{details_tab: :tests} = state), do: FlowTestEditing.layout(state)

  defp marked_layout(state),
    do: if(FlowParallel.version_drawn?(state), do: :canvas, else: state.layout)

  # Why Parallel and Text cannot be picked, as their tooltip; nil when they can.
  defp layouts_off(state) do
    cond do
      no_test_shown?(state) -> "Open or create a test to see it side by side or as text"
      FlowParallel.version_drawn?(state) -> "A saved version is drawn on the diagram"
      true -> nil
    end
  end

  defp tabbed?(state),
    do:
      history_tabs?(state) or execution_tabs?(state) or FlowTests.tabs?(state) or
        FlowState.pipeline_tabs?(state)

  # The records the flow shows, as the assistant's place names them
  # (`data-place`, assets/js/assistant_place.js): the exchange it previews,
  # the revision picked in History, the test shown in Tests.
  defp flow_place_ids(state) do
    exchange =
      case state.preview do
        %{exchange_id: id} when is_binary(id) -> "exchange:" <> id
        _none -> nil
      end

    revision =
      case state do
        %{details_tab: :history, history: %{picked: picked}} when is_integer(picked) ->
          "revision:#{picked}"

        _other ->
          nil
      end

    test =
      case FlowTestEditing.shown(state) do
        %{test: %{id: id}} when not is_nil(id) -> "test:#{id}"
        _none -> nil
      end

    case Enum.reject([exchange, revision, test], &is_nil/1) do
      [] -> nil
      ids -> Enum.join(ids, " ")
    end
  end

  # A step's details: its id, and the called pipeline it is of when it is
  # not the flow's own.
  defp place_ids(node, pipeline_id) do
    step = "step:#{node.id}"

    if node.pipeline_id && node.pipeline_id != pipeline_id,
      do: step <> " pipeline:#{node.pipeline_id}",
      else: step
  end

  defp execution_tab?(state), do: execution_tabs?(state) and state.executions.panel == :execution

  # The test's part picked in Tests, as its tab names it.
  defp test_selection_label(state) do
    case FlowTestEditing.section(state) do
      %{title: title} when is_binary(title) -> title
      %{kind: :request} -> "Request"
      %{kind: :response} -> "Response"
      _other -> selection_label(state.selected)
    end
  end

  # What is picked, as its tab names it.
  defp selection_label(%{kind: :terminal, side: :request}), do: "Request"
  defp selection_label(%{kind: :terminal}), do: "Response"
  defp selection_label(%{kind: :match}), do: "Match"
  defp selection_label(%{kind: :pipeline}), do: "Pipeline"
  defp selection_label(%{kind: :add}), do: "Add step"
  defp selection_label(%{name: name}) when is_binary(name), do: name
  defp selection_label(_node), do: "Step"

  # History comparing two revisions (`FlowHistory.diff/3`), else nil.
  defp history_diff(%{details_tab: :history, history: %{diff: %{} = diff}}), do: diff
  defp history_diff(_state), do: nil

  defp review_failures?(%{details_tab: :tests}), do: false
  defp review_failures?(%{draft: %{dirty?: true}}), do: false

  defp review_failures?(%{tests: %{can_write?: true}} = state),
    do: not FlowRequestDraft.draft?(state) and FlowTests.failing(state) > 0

  defp review_failures?(_state), do: false

  defp history_text?(%{details_tab: :history, history: %{text?: true, diff: %{}}}), do: true
  defp history_text?(_state), do: false

  # A node's mark in the comparison: added, changed or moved; nil.
  defp diff_mark(node, %{diff: %{nodes: nodes}}), do: Map.get(nodes, node.path)
  defp diff_mark(_node, _ctx), do: nil

  # The selected step's result card, while Inline diff is on (in
  # Configuration and Executions: `FlowState.canvas_changes/1`).
  defp selected_result(%{show_result?: true, selected: %{kind: kind, path: path}} = state)
       when kind in [:step, :choice, :try, :cache, :throttle, :circuit_breaker] do
    Map.take(FlowState.canvas_changes(state), [path])
  end

  defp selected_result(_state), do: %{}

  # What the selected step did on the preview's exchange, as a card
  # laid under its box on the canvas, over whatever is below it: each
  # change's changed lines (`FlowStepChanges.compact/1`), removed red and
  # added blue as the details' diff, with how many more.
  attr :id, :string, required: true
  attr :rows, :list, required: true

  defp node_result(%{rows: []} = assigns), do: ~H""

  defp node_result(assigns) do
    ~H"""
    <div
      id={@id}
      class="alternera-flow-node-result"
      data-flow-result
      role="region"
      aria-label="What this step changed on the preview's exchange"
      tabindex="0"
    >
      <span class="alternera-flow-node-result-head">
        <.icon name="hero-eye" class="h-3.5 w-3.5 flex-none text-gray-500 dark:text-gray-400" />
        <span class="alternera-flow-node-name">On this exchange</span>
      </span>
      <div :for={row <- @rows}>
        <span class="alternera-flow-node-result-label">{row.label}</span>
        <span
          :for={{kind, text} <- row.lines}
          class={[
            "alternera-flow-node-result-line",
            "alternera-flow-node-result-" <> Atom.to_string(kind)
          ]}
        >{line_mark(kind)}{text}</span>
        <span :if={row.more > 0} class="alternera-flow-node-result-more">+{row.more} more in the details</span>
      </div>
    </div>
    """
  end

  defp line_mark(:del), do: "- "
  defp line_mark(:add), do: "+ "
  defp line_mark(:note), do: "  "

  # Configuration's live preview of a step: its outcome on the Preview's
  # exchange and what it changed there (`FlowStepChanges`), from the dry
  # run of the pipeline as drawn, which runs again as the draft changes;
  # dimmed while a newer run is on its way.
  attr :id, :string, required: true
  attr :node, :map, required: true
  attr :flow, :map, required: true
  attr :current_user, :any, required: true

  defp live_result(%{flow: %{preview: %{} = preview}} = assigns) do
    assigns = assign(assigns, :updating?, Map.get(preview, :updating?, false))

    ~H"""
    <section
      id={"#{@id}-live"}
      aria-busy={to_string(@updating?)}
      class={[
        "space-y-2 border-t border-gray-200 pt-3 transition-opacity dark:border-gray-700",
        @updating? && "opacity-60"
      ]}
    >
      <div class="flex items-center gap-2">
        <h3 class="alternera-flow-details-heading mb-0 flex-1">On this exchange</h3>
        <span
          :if={@updating?}
          id={"#{@id}-live-updating"}
          class="text-[11px] text-gray-500 dark:text-gray-400"
        >
          Updating…
        </span>
      </div>
      <%!-- Preview's own section for the node: the exchange, the run,
           each outcome with its time and reductions, calls and outputs,
           what it changed, the upstream call. --%>
      <.step_preview id={@id} node={@node} flow={@flow} current_user={@current_user} />
    </section>
    """
  end

  defp live_result(assigns), do: ~H""

  # The steps that call out, and whose time the outside's answer is.
  defp timed?(%{plugin: plugin, pipeline_id: pipeline_id}, pipeline_id)
       when plugin in ["upstream", "request"],
       do: true

  defp timed?(_node, _pipeline_id), do: false

  # The times the flow knows (`FlowTimings`): a Request step's own, as
  # the exchange recorded them, then the dry run's pipeline time and every
  # time the exchange recorded, from its arrival on.
  attr :id, :string, required: true
  attr :node, :map, default: nil
  attr :flow, :map, required: true

  defp timing_section(assigns) do
    timings = FlowTimings.build(assigns.flow)
    run = step_run(assigns.node, timings)

    assigns =
      assign(assigns,
        timings: timings,
        run: run,
        # One attempt is the calls' line itself.
        attempts: if(run && match?([_, _ | _], run.attempts), do: run.attempts, else: []),
        step_us: (run && run.time_us) || 0,
        reductions: (run && run.reductions) || 0,
        pipeline_us: timings && timings.pipeline_us,
        rows: if(timings, do: timings.rows, else: []),
        recorded?: FlowState.recorded_view?(assigns.flow),
        # An Upstream the exchange never reached (a step of Before
        # answered): the exchange's times are not its.
        unreached?: unreached_upstream?(assigns.node, timings)
      )

    ~H"""
    <section
      :if={not @unreached? and (@run || @pipeline_us || @rows != [])}
      id={"#{@id}-timing"}
    >
      <h3 class="alternera-flow-details-heading">Timing</h3>
      <.alternera_detail_list layout="rows" size="xs">
        <:item :if={@run} label="This step's calls">
          <.response_time
            us={@run.outbound_us}
            title="Every attempt and redirect, as the exchange recorded them"
          />
        </:item>
        <:item :for={attempt <- @attempts} label={attempt_label(attempt)}>
          <span class="tabular-nums">{format_us(attempt.time_us)}</span>
        </:item>
        <:item :if={@step_us > 0} label="This step, calls included">
          <span class="tabular-nums">{format_us(@step_us)}</span>
        </:item>
        <:item :if={@reductions > 0} label="This step's reductions">
          <span class="tabular-nums">{FormatHelpers.format_reductions(@reductions)}</span>
        </:item>
        <:item
          :if={@pipeline_us}
          label={if(@recorded?, do: "This pipeline", else: "This pipeline (dry run)")}
        >
          <span class="tabular-nums">{format_us(@pipeline_us)}</span>
        </:item>
        <:item :for={{label, us, title} <- @rows} label={label}>
          <span class="tabular-nums" title={title}>{format_us(us)}</span>
        </:item>
      </.alternera_detail_list>
      <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
        {timing_note(@run, @recorded?)}
      </p>
    </section>
    """
  end

  defp timing_note(_run, true), do: "As the exchange recorded them."

  defp timing_note(nil, false),
    do: "The dry run calls nothing: the response times are the exchange's, as it ran."

  defp timing_note(_run, false),
    do: "This step's times are as the exchange recorded them: the dry run calls nothing."

  # The exchange has a response time but none is the upstream's
  # (`FlowTimings`' `upstream_us`): the request side answered. One with no
  # response time at all (the upstream failed) keeps its section.
  defp unreached_upstream?(%{pivot?: true}, %{upstream_us: nil, response_us: us})
       when is_integer(us),
       do: true

  defp unreached_upstream?(_node, _timings), do: false

  defp step_run(%{plugin: "request", path: path}, %{} = timings),
    do: Map.get(timings.steps, path)

  defp step_run(_node, _timings), do: nil

  defp attempt_label(%{attempt: attempt, status: status}) do
    ["Attempt", attempt, status && "· #{status}"]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp frame_class_label(:matches), do: "wraps"
  defp frame_class_label(:may_match), do: "may wrap"
  defp frame_class_label(:call), do: "called"

  defp frame_class_title(:matches), do: "Takes every request this pipeline takes"

  defp frame_class_title(:may_match),
    do: "Takes some of the requests this pipeline takes, depending on the request"

  defp frame_class_title(:call),
    do: "Runs here as part of this step; its host, conditions and priority do not apply"

  # What the Preview's rows are: a dry run of the pipeline as drawn (the
  # draft, or the saved one), as the editor previews it; a wrapper's
  # recorded run; a called pipeline's under its Call step.
  defp preview_run_note(flow, node) do
    case {FlowState.split_scope(node.path), flow.draft} do
      {{"w" <> _index, _local}, _draft} ->
        "Recorded on this exchange."

      _any when flow.details_tab == :executions ->
        cond do
          FlowState.recorded_view?(flow) ->
            "Recorded on this exchange."

          FlowState.historical?(flow) ->
            "A dry run of revision #{flow.revision.number} on this exchange."

          true ->
            preview_run_note(%{flow | details_tab: :configuration}, node)
        end

      {_own_or_called, %{dirty?: true}} ->
        "A dry run of your draft on this exchange, as the editor previews it." <> others_run(flow)

      _saved ->
        what = if FlowRequestDraft.drawn?(flow), do: "request's draft", else: "saved pipeline"

        "A dry run of the #{what} on this exchange, as the editor previews it." <>
          others_run(flow)
    end
  end

  defp others_run(%{request_drafts: drafts}) when map_size(drafts) > 0,
    do: " The request's other drafts run in it too, as last saved."

  defp others_run(_flow), do: ""

  defp preview_kind_label(:opened), do: "Linked exchange"
  defp preview_kind_label(:selected), do: "Selected execution"
  defp preview_kind_label(:source), do: "Connected exchange"
  defp preview_kind_label(:last), do: "Last match"

  defp exchange_label(%{method: method} = exchange) when is_binary(method) do
    url = Map.get(exchange, :url) || Map.get(exchange, :original_url) || ""
    path = URI.parse(to_string(url)).path || ""
    String.trim("#{method} #{path}")
  end

  defp exchange_label(_gone_or_error), do: nil

  defp section_label(:before), do: "Before · request"
  defp section_label(:implementation), do: "Implementation"
  defp section_label(:after), do: "After · response"
  defp section_label(_on_error), do: "On error"

  # A step's settings as `{rows, blocks}`: a short value is a row, a long
  # or many-line text and a structured value a block (`{label, text}`) of
  # its own, after the rows. An empty list or map says "none".
  @block_length 80

  defp settings_parts(settings) when is_map(settings) and settings != %{} do
    language = Map.get(settings, "language")

    settings
    |> Enum.sort_by(fn {key, _value} -> {key in ["source", "body", "template"], key} end)
    |> Enum.reduce({[], []}, fn {key, value}, {rows, blocks} ->
      label = setting_label(key, language)

      case setting_part(value) do
        :skip -> {rows, blocks}
        {:row, text} -> {[{label, text} | rows], blocks}
        {:block, text} -> {rows, [{label, text} | blocks]}
      end
    end)
    |> then(fn {rows, blocks} -> {Enum.reverse(rows), Enum.reverse(blocks)} end)
  end

  defp settings_parts(_settings), do: {[], []}

  # One setting's value: a row, a block of its own, or nothing.
  defp setting_part(nil), do: :skip
  defp setting_part(empty) when empty in [[], %{}, ""], do: {:row, "none"}

  defp setting_part(text) when is_binary(text) do
    if String.contains?(text, "\n") or String.length(text) > @block_length,
      do: {:block, text},
      else: {:row, text}
  end

  defp setting_part(scalar) when is_number(scalar) or is_boolean(scalar),
    do: {:row, to_string(scalar)}

  defp setting_part(list) when is_list(list) do
    joined = if Enum.all?(list, &(is_binary(&1) or is_number(&1))), do: Enum.join(list, ", ")

    if joined && String.length(joined) <= @block_length,
      do: {:row, joined},
      else: {:block, Jason.encode!(list, pretty: true)}
  end

  defp setting_part(other), do: {:block, Jason.encode!(other, pretty: true)}

  defp setting_label("source", language) when is_binary(language),
    do: "Source (#{String.capitalize(language)})"

  defp setting_label(key, _language) do
    key |> to_string() |> String.replace("_", " ") |> String.capitalize()
  end

  # The overlay (`FlowState.outcomes/1`): what a node did on the preview
  # exchange (Configuration) or in the test picked (Tests), and whether it
  # sat idle (its pipeline ran there, it did not). Nothing in History.
  defp outcome(node, %{outcomes: {map, _scopes}}), do: Map.get(map, node.path)

  defp idle?(node, %{outcomes: {map, scopes}} = ctx) do
    scope =
      case FlowState.split_scope(node.path) do
        {nil, _local} -> ""
        {scope, _local} -> scope <> ":"
      end

    # The Upstream or Continue is no step a dry run reports (it uses the
    # recorded response): it never fades. Nor does a Try or a branch with a
    # step inside it that ran: it reports no outcome of its own, and its
    # fade would take that step down with it.
    not node.pivot? and MapSet.member?(scopes, scope) and not Map.has_key?(map, node.path) and
      not ran_inside?(node, map) and not plain?(node.path, ctx[:plain] || [])
  end

  # The paths the preview never fades: the selected node and the nodes the
  # draft adds, which no recorded exchange could have reached. A faded
  # container fades all it holds, so the containers around them stay plain
  # too (their other contents fade one by one), and so does what they hold.
  defp plain_paths(state) do
    selected =
      case state.selected do
        %{path: path} when is_binary(path) -> [path]
        _other -> []
      end

    selected ++ added_paths(state)
  end

  # With a draft open, `drawn_from` is its document (`FlowState.build/3`).
  defp added_paths(%{draft: %{}, drawn_from: %{} = document, pipeline: %{} = saved}) do
    saved_ids =
      for key <- Flow.keys(),
          {node, _path} <- Node.flatten(Flow.get(saved, key), key),
          id = Node.id(node),
          into: MapSet.new(),
          do: id

    for key <- Flow.keys(),
        {node, path} <- Node.flatten(Flow.get(document, key), key),
        not MapSet.member?(saved_ids, Node.id(node)),
        do: path
  end

  defp added_paths(_state), do: []

  defp plain?(path, plain) do
    Enum.any?(plain, fn kept ->
      kept == path or String.starts_with?(kept, path <> "/") or
        String.starts_with?(path, kept <> "/")
    end)
  end

  defp ran_inside?(%{path: path}, map) do
    inside = path <> "/"
    Enum.any?(map, fn {key, _outcome} -> String.starts_with?(key, inside) end)
  end

  attr :outcome, :map, default: nil
  attr :call_us, :integer, default: nil, doc: "the call's or the response's time (`call_us/2`)"
  attr :call_title, :string, default: "Response time, as the exchange recorded it"

  defp outcome_pill(%{outcome: nil, call_us: nil} = assigns), do: ~H""

  defp outcome_pill(assigns) do
    ~H"""
    <span class="inline-flex flex-wrap items-center gap-1.5 self-start whitespace-nowrap">
      <%!-- The outcome's colour comes from a helper that returns a class. --%>
      <span
        :if={@outcome}
        class={["alternera-pill", PipelineExecutionComponents.outcome_class(@outcome.outcome)]}
      >
        {@outcome.label}
      </span>
      <%!-- A Call or a For each charges nothing of its own: the time is on
           the steps it called. --%>
      <.node_time :if={@outcome && (@outcome[:time_us] || 0) > 0} us={@outcome.time_us} />
      <.response_time :if={@call_us} us={@call_us} title={@call_title} />
    </span>
    """
  end

  # How long the outside took to answer, as the exchange recorded it
  # (`FlowTimings`): purple, apart from the outcomes' colours and the
  # pipeline's own time beside it.
  attr :us, :integer, required: true
  attr :title, :string, default: "Response time, as the exchange recorded it"
  attr :rest, :global

  defp response_time(assigns) do
    ~H"""
    <.alternera_badge color="purple" class="tabular-nums" title={@title} {@rest}>
      <.icon name="hero-clock" class="w-3 h-3 mr-0.5" />{format_us(@us)}
    </.alternera_badge>
    """
  end

  # The Upstream step's response time, a Request step's calls', for a
  # step of this pipeline (not a wrapper's or a callee's).
  defp call_us(%{plugin: plugin, path: path}, %{timings: %{} = timings}) do
    case {plugin, FlowState.split_scope(path)} do
      {"upstream", {nil, _local}} -> timings.upstream_us
      {"request", {nil, local}} -> Map.get(timings.calls, local)
      _other -> nil
    end
  end

  defp call_us(_node, _ctx), do: nil

  defp call_title(%{plugin: "request"}),
    do: "Outbound: every attempt and redirect, as the exchange recorded them"

  defp call_title(_node), do: "Response time, as the exchange recorded it"

  # A step's or the match's time on its box, beside its outcome. `label`
  # says what the time covers when it is more than the box's own (the
  # match As recorded, `FlowState.recorded_match/1`).
  attr :us, :any, required: true
  attr :label, :string, default: nil

  defp node_time(%{us: nil} = assigns), do: ~H""

  defp node_time(assigns) do
    ~H"""
    <.duration_text
      us={@us}
      label={@label || "Time on this exchange"}
      class="alternera-flow-node-id tabular-nums"
    />
    """
  end

  # A Call step stores only its callee's id, which its plugin's summary
  # repeats; the callee's name says more while it exists.
  # An opener's and its Close's badge title and details line (`ExchangePairs`).
  defp pair_title(%{role: :opener, id: id}),
    do: "Opens the rest of the exchange; Close #{id} in After closes it"

  defp pair_title(%{role: :close, id: id}), do: "Closes #{id}, the step in Before it pairs with"

  defp pair_text(%{pair: %{role: :opener}, plugin: plugin}, _graph),
    do: "#{ExchangePairs.opener_holds(plugin)} The After steps above the Close run inside."

  defp pair_text(%{pair: %{role: :close, id: id}}, graph) do
    {kind, settings} =
      case FlowGraph.find_by_id(graph, id) do
        %{plugin: plugin} = opener -> {plugin, Map.get(opener, :settings)}
        nil -> {nil, nil}
      end

    Enum.join(
      [
        "Close #{id}: #{ExchangePairs.close_does(kind)}. The After steps above it run inside, those below outside."
        | List.wrap(ExchangePairs.close_lands(kind, ExchangePairs.on_refusal(settings)))
      ],
      " "
    )
  end

  # An Async step starts the pipeline it names, which runs on its own; a
  # Call or For each calls it.
  defp call_verb(%{plugin: "async"}), do: "Starts "
  defp call_verb(_node), do: "Calls "

  defp summary(%{calls: id} = node, called, _script_called) when is_binary(id) do
    case called[id] do
      nil -> node.summary
      name -> call_verb(node) <> name
    end
  end

  # A Script's calls are in its source, out of sight on the card.
  defp summary(%{script_calls: [_ | _] = targets, summary: summary}, _called, script_called)
       when is_binary(summary) do
    case targets do
      [target] -> summary <> ", calls " <> script_callee_name(script_called, target)
      _several -> summary <> ", calls #{length(targets)} pipelines"
    end
  end

  defp summary(node, _called, _script_called), do: node.summary

  defp script_callee_name(script_called, target) do
    case script_called[target] do
      nil -> target
      callee -> callee.name
    end
  end

  @doc """
  What a flow at an earlier revision says it draws (`FlowState.revision()`,
  `FlowState.read_revision/5`): the revision that ran and when it was
  saved, with a link to the pipeline as it is now while it exists; or, when
  no version holds the revision, that the flow shows the pipeline as it is
  now. Nothing for a flow of the saved pipeline.
  """
  attr :id, :string, required: true
  attr :revision, :map, default: nil
  attr :pipeline_id, :any, required: true
  attr :current_user, :any, required: true
  attr :size, :atom, default: :md
  attr :class, :any, default: "mb-4"

  def revision_callout(
        %{revision: %{missing?: false, number: number, current: current}} = assigns
      )
      when current != number do
    ~H"""
    <.callout id={@id} kind={:info} size={@size} class={@class}>
      This is revision {@revision.number} of the pipeline, as it ran<span :if={@revision.saved_at}>
        (saved {LastMatch.absolute_time(@revision.saved_at, @current_user)})</span>.
      <%= if @revision.current do %>
        It is at revision {@revision.current} now: <.link
          id={@id <> "-current"}
          navigate={flow_path(to_string(@pipeline_id))}
          data-workbench-open={workbench_key(to_string(@pipeline_id))}
          class="font-medium underline"
        >
          show the current pipeline
        </.link>.
      <% end %>
      Nothing can be changed here.
    </.callout>
    """
  end

  def revision_callout(%{revision: %{missing?: true}} = assigns) do
    ~H"""
    <.callout id={@id} kind={:warning} size={@size} class={@class}>
      Revision {@revision.number}, the one that ran, is not kept: no version of the pipeline
      holds it. The flow shows the pipeline as it is now (revision {@revision.current}).
    </.callout>
    """
  end

  def revision_callout(assigns), do: ~H""

  @doc """
  The Open flow link to a pipeline's flow: a Workbench tab
  (`workbench_key/3`), its `href` the flow page (`flow_path/3`).
  It previews `exchange_id` and brings `step_id` into view, when given.
  """
  attr :id, :string, required: true
  attr :pipeline_id, :string, required: true
  attr :can_write?, :boolean, required: true
  attr :exchange_id, :string, default: nil
  attr :step_id, :string, default: nil
  attr :class, :string, default: "alternera-btn alternera-btn-secondary alternera-btn-sm"

  def edit_link(assigns) do
    ~H"""
    <.link
      id={@id}
      navigate={flow_path(to_string(@pipeline_id), @exchange_id, step: @step_id)}
      data-workbench-open={workbench_key(to_string(@pipeline_id), @exchange_id, step: @step_id)}
      class={@class}
    >
      <.icon name={if @can_write?, do: "hero-pencil", else: "hero-eye"} class="w-4 h-4 mr-1" />
      Open flow
    </.link>
    """
  end
end
