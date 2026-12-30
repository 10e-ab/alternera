defmodule AlterneraWeb.PipelinesLive.FlowParallel do
  @moduledoc """
  The flow's Parallel layout: the pipeline editor's cards
  (`PipelinesLive.Editor`, its sections side by side) in the flow's frame,
  in place of the canvas. Horizontal and Vertical draw the canvas; the
  layout switch (`FlowFrame`) picks among the three, and the flow's sections
  (Configuration, Tests, Executions, History) stay: in Parallel, Executions
  and History list in a column beside the editor, which is read-only
  (`can_save?/1`). Tests has a Parallel of its
  own, the test's (`FlowTestEditing.layout/1`), and leaves this one.

  Both hosts of the flow (the page, `PipelinesLive.Flow`, and the
  Workbench tab, `Workbench.PipelineFlowItem`) draw the editor with
  `PipelineEditorHost`: its footer (`save_bar`), and its messages
  (`message/3`) as what the host does next. The state is `FlowState`'s
  `parallel`: the host's view of the editor (`host`), the editing session
  it joined (`session`, left when the layout goes back to the canvas or
  the Workbench stops drawing the tab) and the step to bring into view
  (`reveal`). A page closed needs nothing: the session monitors the
  process that joined and drops its participant when it goes.

  Parallel is for a pipeline as it is now, not an earlier revision (read
  only, drawn). A new pipeline has it too: the canvas and the editor work on
  one draft, the session of its document id (`FlowState.new_pipeline/4`). The
  editor is given the blank pipeline with no id and that document id
  (`new_document_id`), so it joins the draft and
  takes what it holds; its Create ends in `{:created_open, pipeline}`, which
  sets `created` and asks the host for `:created`: the host moves to the
  created pipeline's flow in the same layout (`carry_over/3`). The draft
  discarded leaves the host nothing to show: `{:gone, level, text}`. Someone
  else's Create or Discard, on any layout, ends the same way (`ended/2`).

  The Text layout (`layout: :text`) is the same editor in its text mode
  (`Editor.TextMode`): the pipeline as YAML in place of the cards, the
  preview beside it. Everything here holds for both; `parallel?/1` is
  true for either, `text?/1` for Text alone.
  """

  require Logger

  alias Alternera.Pipelines.Releases
  alias AlterneraWeb.Live.Shared.EditorSession
  alias AlterneraWeb.Live.Shared.PipelineEditorHost
  alias AlterneraWeb.PipelinesLive.FlowEditing
  alias AlterneraWeb.PipelinesLive.FlowGraph
  alias AlterneraWeb.PipelinesLive.FlowHistory
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.FlowTriggers

  @created_message "Pipeline created."
  @reading_note "Read-only on this tab: change the pipeline on Configuration."

  @type t :: %{
          optional(:presence) => %{participants: [map()], me: String.t() | nil},
          host: PipelineEditorHost.state(),
          session: %{editor_id: String.t(), pid: pid(), participant_id: String.t()} | nil,
          reveal: {String.t(), reference()} | nil,
          step: String.t() | nil,
          hand_over: String.t() | nil,
          draft: %{name: String.t() | nil, pipeline: map()} | nil,
          outer_ids: [String.t()],
          called_drafts: %{String.t() => map()}
        }

  @doc """
  No editor shown. `draft` and `outer_ids` are what the drawn editor last
  told of its unsaved draft and the pipelines its preview runs on the way
  out (`{:pipeline_editor_draft, draft, outer_ids}`), `called_drafts` the
  drafts of the flows open beside it that its preview runs in place of
  saved pipelines (`Workbench.PipelineFlowItem.sync_called_drafts/2`).
  `presence`, once the editor has told it, is who is in its draft, for the
  Workbench's title row (`FlowComponents.frame_presence/1`). `hand_over`
  is the flow's own participant in the draft when the editor was drawn,
  whose place the editor's join takes (`set_layout/3`).
  """
  @spec new() :: t()
  def new,
    do: %{
      host: PipelineEditorHost.new_state(),
      session: nil,
      reveal: nil,
      step: nil,
      hand_over: nil,
      draft: nil,
      outer_ids: [],
      called_drafts: %{}
    }

  # The layouts that draw the editor, by the name the switch sends.
  @layouts %{"parallel" => :parallel, "text" => :text}

  @doc "Whether the flow draws the editor: its cards (Parallel) or its text (Text)."
  @spec parallel?(map()) :: boolean()
  def parallel?(%{layout: layout}) when layout in [:parallel, :text], do: true
  def parallel?(_state), do: false

  @doc """
  Whether the editor is what shows. Not while History draws an earlier
  version (or, in a request's draft, any of the pipeline's): the editor holds
  its session's document and no version, so the canvas shows it, whatever the
  layout, and the editor stays hidden with its state.
  """
  @spec shown?(map()) :: boolean()
  def shown?(state), do: parallel?(state) and not version_drawn?(state)

  @doc "Whether History draws a version the editor does not hold (`shown?/1`)."
  @spec version_drawn?(map()) :: boolean()
  def version_drawn?(%{details_tab: :history} = state),
    do: FlowState.historical?(state) or FlowState.view_only?(state)

  def version_drawn?(_state), do: false

  @doc "Whether the flow draws the editor's text (`Editor.TextMode`)."
  @spec text?(map()) :: boolean()
  def text?(%{layout: :text}), do: true
  def text?(_state), do: false

  @doc """
  Whether Parallel can be picked: a pipeline as it is now, new or saved,
  not a revision Executions draws read only (`FlowState.view_only?/1`), nor
  As recorded while it shows an execution (`FlowState.recorded_view?/1`):
  that is the canvas.
  """
  @spec available?(map()) :: boolean()
  def available?(state),
    do:
      not FlowState.historical?(state) and not FlowState.view_only?(state) and
        not recorded_shown?(state)

  # As recorded showing an execution: that is drawn on the canvas.
  defp recorded_shown?(%{executions: %{picked: picked}} = state) when is_binary(picked),
    do: FlowState.recorded_view?(state)

  defp recorded_shown?(_state), do: false

  @doc """
  The layout a flow opens in: the one its address names
  (`?pipeline_layout=`), else the user's `default_editor_layout`, nil when
  neither names one.
  """
  @spec wanted_layout(map(), map()) :: String.t() | nil
  def wanted_layout(%{"pipeline_layout" => layout}, _user)
      when layout in ~w(horizontal vertical parallel text),
      do: layout

  def wanted_layout(_query, user), do: user.default_editor_layout

  @doc """
  The layout picked (`"parallel"`, `"text"` or `"canvas"`, the Horizontal
  or Vertical the canvas hook keeps). Into Parallel or Text the flow's own
  edit mode ends (the editor edits the draft) and the step selected is
  brought into view. The flow's own participant in the draft is not left
  here: the editor's join takes its place (`hand_over`, `Session.join/3`'s
  `replaces:`), so the session is never without a participant in between,
  where it could idle out and take a new pipeline's draft, and what was
  typed on the canvas, with it. Between the two the editor stays in its
  session; back on the canvas the editor's session is left and the draft
  drawn again. The step last gone into in the editor (`step`) waits for
  `select_step/2`: a draft joined only by the editor is out of reach
  until the flow joins it itself (`FlowEditing.settle/2`).
  """
  @spec set_layout(map(), String.t(), term()) :: map()
  def set_layout(state, name, _user) when is_map_key(@layouts, name) do
    layout = Map.fetch!(@layouts, name)

    cond do
      state.layout == layout ->
        state

      parallel?(state) ->
        text_comparison(%{state | layout: layout})

      available?(state) ->
        state = FlowEditing.stand_down(state)

        text_comparison(%{
          state
          | layout: layout,
            parallel: %{
              state.parallel
              | reveal: reveal(state),
                step: nil,
                hand_over: state.own_client
            }
        })

      true ->
        Logger.warning(
          "Pipeline flow: #{name} refused on #{inspect(state.pipeline.id)}: an earlier revision"
        )

        state
    end
  end

  def set_layout(%{layout: layout} = state, "canvas", user) when layout in [:parallel, :text] do
    state
    |> leave()
    |> Map.put(:layout, :canvas)
    |> FlowState.follow_draft(user)
  end

  def set_layout(state, _canvas, _user), do: state

  # In Text, History's comparison is the text diff: no cards to mark.
  defp text_comparison(%{layout: :text} = state), do: FlowHistory.as_text(state)
  defp text_comparison(state), do: state

  # The selected step, for the editor to bring into view (by its id; a
  # fresh ref each time so the same step is revealed again). The flow's
  # own graph holds this pipeline's steps alone: a wrapper's or a callee's
  # path is not found there.
  defp reveal(%{selected: %{path: path}} = state) do
    with %{} = node <- FlowGraph.find(state.flow, path),
         id when is_binary(id) <- Map.get(node, :id) do
      {id, make_ref()}
    else
      _none -> nil
    end
  end

  defp reveal(_state), do: nil

  @doc """
  Back on the canvas, the step gone into in the editor is selected; one the
  drawn flow does not have selects nothing new. Runs after the flow has
  joined the draft, so a step only the draft holds is found.
  """
  @spec select_step(map(), term()) :: map()
  def select_step(%{layout: :canvas, parallel: %{step: id}} = state, user) when is_binary(id) do
    state = put_in(state.parallel.step, nil)

    case FlowGraph.find_by_id(state.flow, id) do
      %{path: path} -> FlowState.select(state, path, user)
      nil -> state
    end
  end

  def select_step(state, _user), do: state

  @doc """
  Brings the step `id` into view, as a link asked (`?step=<id>`, a link
  the assistant writes): in Parallel or Text the editor scrolls to its
  card (`reveal`), on the canvas its details open. Anything but a step id,
  or a step the drawn flow does not have, changes nothing.
  """
  @spec show_step(map(), String.t(), term()) :: map()
  def show_step(state, id, user) when is_binary(id) do
    cond do
      not Regex.match?(~r/\A[\w:.\-]{1,80}\z/, id) ->
        Logger.warning("Pipeline flow: ignoring step=#{inspect(id)}: not a step id")
        state

      parallel?(state) ->
        put_in(state.parallel.reveal, {id, make_ref()})

      true ->
        case FlowGraph.find_by_id(state.flow, id) do
          %{path: path} ->
            FlowState.select(state, path, user)

          nil ->
            Logger.warning(
              "Pipeline flow: step=#{inspect(id)} is not a step of #{inspect(state.pipeline.id)}"
            )

            state
        end
    end
  end

  @doc """
  Lets go of the editor's editing session: the layout went back to the
  canvas, or the host stopped drawing it. The draft stays; who was in it
  as the editor saw it (`presence`, the Workbench's title row) goes, so
  the next editor's word is the first one shown.
  """
  @spec leave(map()) :: map()
  def leave(%{parallel: %{session: nil} = parallel} = state),
    do: %{state | parallel: parallel |> Map.put(:draft, nil) |> Map.delete(:presence)}

  def leave(%{parallel: parallel} = state) do
    EditorSession.leave(parallel.session)

    parallel =
      %{
        parallel
        | session: nil,
          host: PipelineEditorHost.stay(parallel.host),
          draft: nil
      }
      |> Map.delete(:presence)

    %{state | parallel: parallel}
  end

  @doc """
  What a flow that just created its pipeline hands to the created pipeline's
  (`created`, read by the Workbench tab): its layout and the save's warnings
  for the footer.
  """
  @spec carry_over(map(), map(), term()) :: map()
  def carry_over(created, %{layout: layout} = state, user) when layout in [:parallel, :text] do
    created = set_layout(created, Atom.to_string(layout), user)
    put_in(created.parallel.host.save_warnings, state.parallel.host.save_warnings)
  end

  def carry_over(created, _canvas, _user), do: created

  @doc """
  What the host says once the pipeline is created: whether it is live yet, and
  the save's warnings with it.
  """
  @spec created_message(map()) :: String.t()
  def created_message(%{parallel: %{host: %{save_warnings: %{warnings: warnings}}}} = state) do
    created_note(state) <> " " <> PipelineEditorHost.save_warnings_notice(warnings)
  end

  def created_message(state), do: created_note(state)

  defp created_note(%{created_by: by} = state) when is_binary(by),
    do: "Pipeline created by #{by}." <> Releases.save_note(state.tenant_id)

  defp created_note(state), do: @created_message <> Releases.save_note(state.tenant_id)

  @doc """
  A new pipeline's draft ended (`Editing.EndedDrafts`), as `message/3`
  answers: `:created` with `created` set, or `{:gone, level, text}`. The host
  calls it once the mailbox has caught up, when its own Create or Discard
  has had its say, and ignores it if `created` is set by then.
  """
  @spec ended(map(), map()) :: {map(), [term()]}
  def ended(state, %{outcome: {:created, id}} = info),
    do: {%{state | created: id, created_by: who(state, info)}, [:created]}

  def ended(state, %{outcome: :discarded} = info),
    do: {state, [{:gone, :info, ended_message(state, info)}]}

  @doc "What a participant on an ended draft is told: `state` and `info`, or who and the outcome."
  @spec ended_message(map() | String.t() | nil, map() | term()) :: String.t()
  def ended_message(%{} = state, %{outcome: outcome} = info),
    do: ended_message(who(state, info), outcome)

  def ended_message(nil, {:created, _id}), do: "This pipeline was created."
  def ended_message(by, {:created, _id}), do: "This pipeline was created by #{by}."
  def ended_message(nil, :discarded), do: "This new pipeline's draft was discarded."
  def ended_message(by, :discarded), do: "This new pipeline's draft was discarded by #{by}."

  # Who ended it, unless it was this flow's own participant.
  defp who(state, %{by: by, participant_id: participant_id}) do
    own = [
      get_in(state, [:draft, :participant_id]),
      get_in(state, [:parallel, :session, :participant_id])
    ]

    if participant_id not in own, do: by
  end

  @doc "The editor component's id: one per pipeline. It ends up in a DOM id."
  @spec editor_id(map()) :: String.t()
  def editor_id(%{pipeline: %{id: "new:" <> uuid}}), do: "flow-parallel-new-" <> uuid

  def editor_id(state) do
    case FlowRequestDraft.row(state) do
      nil -> "flow-parallel-#{state.pipeline.id}"
      draft -> "flow-parallel-draft-#{draft.id}"
    end
  end

  @doc """
  The editor component's assigns, for `host_tag` (the Workbench tab's
  key; nil on the page) and `dom_prefix`. Built only from what the editor
  should follow, so a host assigns it whole and an unchanged map does not
  run the editor's preview again.
  """
  @spec editor_assigns(map(), term(), String.t() | nil, String.t()) :: map()
  def editor_assigns(state, user, host_tag, dom_prefix) do
    %{
      id: editor_id(state),
      pipeline: editor_pipeline(state),
      tenant_id: state.tenant_id,
      current_user: user,
      # Executions and History look at the pipeline: the editor is there to
      # read. Watching another editor is not passed on: the editor learns it
      # from its session and offers Start editing once the other leaves.
      read_only: not writes_here?(state),
      read_only_note: if(state.can_write? and not writes_here?(state), do: @reading_note),
      new_document_id: if(FlowState.new?(state), do: to_string(state.pipeline.id)),
      preview_choice: editor_choice(state.preview_choice),
      opened_is_selection: state.preview_choice == :selected,
      opened_from_exchange_id: state.opened_exchange_id,
      reveal_step: state.parallel.reveal,
      hand_over: state.parallel.hand_over,
      host_tag: host_tag,
      # A request's draft calls the request's others; the Workbench gives it none.
      called_drafts: Map.merge(state.parallel.called_drafts, state.request_drafts),
      dom_prefix: dom_prefix,
      embedded: true,
      text_mode: text?(state),
      force_collapsed: force_collapsed(state.details_tab),
      diff_marks: diff_marks(state),
      # The Details column's Triggers, as the Pipeline panel has them.
      triggers: if(FlowTriggers.offered?(state), do: state.triggers)
    }
  end

  # A new pipeline is the one it started as (`FlowState.new_pipeline/4`'s
  # `seed_pipeline`, blank or seeded), with no id: `new_document_id` is its
  # draft, which holds what was typed.
  defp editor_pipeline(state) do
    cond do
      not FlowState.new?(state) -> state.pipeline
      state.seed_pipeline -> state.seed_pipeline
      true -> PipelineEditorHost.blank_pipeline(state.tenant_id)
    end
  end

  # The editor knows the exchange it was opened on, not a list's pick.
  defp editor_choice(:selected), do: "opened"
  defp editor_choice(nil), do: nil
  defp editor_choice(choice), do: Atom.to_string(choice)

  # History comparing two versions (`FlowHistory.diff/3`), as the editor
  # marks it: each step added, changed or moved since the older, by its id
  # (the diff is by the drawn flow's paths), and the sections holding one.
  # A wrapper's or a callee's step is not this pipeline's. Nothing while
  # the comparison is shown as text.
  defp diff_marks(
         %{details_tab: :history, history: %{diff: %{nodes: nodes}, text?: false}} = state
       ) do
    marked =
      for {path, mark} <- nodes,
          section = hd(String.split(path, "/")),
          not String.contains?(section, ":"),
          %{} = node <- [FlowGraph.find(state.flow, path)],
          id = Map.get(node, :id),
          is_binary(id),
          do: {id, Atom.to_string(mark), section}

    %{
      steps: Map.new(marked, fn {id, mark, _section} -> {id, mark} end),
      sections: marked |> Enum.map(&elem(&1, 2)) |> Enum.uniq()
    }
  end

  defp diff_marks(_state), do: %{steps: %{}, sections: []}

  # The editor's column a tab folds: History lists versions, not a run, so
  # no Preview. Executions is a preview: both stay open.
  defp force_collapsed(:history), do: "preview"
  defp force_collapsed(_configuration), do: ""

  # May write, on the tab that changes the pipeline.
  defp writes_here?(state), do: state.can_write? and state.details_tab == :configuration

  @doc "Whether this user changes the pipeline in the editor: may write, not only watching."
  @spec can_edit?(map()) :: boolean()
  def can_edit?(state), do: state.can_write? and not state.parallel.host.watching

  @doc "Whether the editor is open for changes, and the footer's Save shows: not on a tab that reads."
  @spec can_save?(map()) :: boolean()
  def can_save?(state), do: can_edit?(state) and state.details_tab == :configuration

  @doc "The last save's warnings for the footer, or nil."
  @spec save_warnings(map()) :: [String.t()] | nil
  def save_warnings(state),
    do: PipelineEditorHost.save_warnings(state.parallel.host, state.pipeline)

  @doc "The editing session the editor is in, for the Workbench's routing."
  @spec editing_key(map()) :: term()
  def editing_key(state),
    do: FlowState.draft_key(state)

  @doc """
  One of the editor's messages (`PipelineEditorHost.message/2`), as the
  flow's next state and what the host does: `{:forward, message}` (a
  `send_update` of the editor with `editing_message:`), `{:notify, level,
  text}` (a toast), `:refresh` (the pipeline was saved: read it again),
  `:created` (a new pipeline was created: `created` is its id, move to its
  flow) and `{:gone, level, text}` (a new pipeline's draft ended and there is
  nothing to show: say so and leave). `:unhandled` for anything else, or
  while the editor is not drawn.
  """
  @spec message(map(), term(), term()) :: {map(), [term()]} | :unhandled
  def message(%{layout: layout} = state, message, _user)
      when layout in [:parallel, :text] do
    case PipelineEditorHost.message(message, state.parallel.host) do
      :unhandled -> :unhandled
      {effect, host} -> effect(after_host(state, host), effect)
    end
  end

  def message(_state, _message, _user), do: :unhandled

  # The closing question is the flow's, while it is about the editor's draft:
  # once that is clean (a save with the question up) nothing is left to ask.
  defp after_host(%{parallel: parallel} = state, host) do
    %{
      state
      | parallel: %{parallel | host: host},
        close_warning: state.close_warning and host.dirty
    }
  end

  defp effect(state, :none), do: {state, []}

  # The session the drawn editor joined; an editor of another pipeline
  # (an older render) leaves at once. The flow's own participant, kept
  # through the switch (`set_layout/3`), is gone by now (the editor's join
  # took its place) or leaves here (an editor that only watches).
  defp effect(state, {:session, editor_id, pid, participant_id}) do
    session = %{editor_id: editor_id, pid: pid, participant_id: participant_id}

    if editor_id == editor_id(state) do
      case state.parallel.session do
        %{pid: previous} = old when previous != pid -> EditorSession.leave(old)
        _same_or_none -> :ok
      end

      state = FlowEditing.leave(state)
      {put_in(state.parallel.session, session), []}
    else
      EditorSession.leave(session)
      {state, []}
    end
  end

  defp effect(state, {:forward, _key, message}), do: {state, [{:forward, message}]}

  defp effect(state, {:kept_open, _pipeline}),
    do: {state, [:refresh, {:notify, :info, saved_message(state, :updated)}]}

  # Already followed (`ended/2`): the editor's own word on the same Create.
  defp effect(%{created: id} = state, {:created_open, _pipeline}) when is_binary(id),
    do: {state, []}

  # The editor's Create: the host moves to the created pipeline's flow.
  defp effect(state, {:created_open, pipeline}),
    do: {%{state | created: to_string(pipeline.id)}, [:created]}

  # A create whose pipeline could not be read back (logged): no flow to go to.
  defp effect(%{pipeline: %{id: "new:" <> _uuid}} = state, {:saved, action, _warnings}),
    do: {state, [{:gone, :info, saved_message(state, action)}]}

  # Save and close has nothing to close here: the flow stays, saved.
  defp effect(state, {:saved, action, _warnings}),
    do: {state, [:refresh, {:notify, :info, saved_message(state, action)}]}

  # A new pipeline is only its draft: discarded, no flow is left to draw.
  defp effect(%{pipeline: %{id: "new:" <> _uuid}} = state, {:discarded, message}),
    do: {state, [{:gone, :info, message}]}

  defp effect(state, {:discarded, message}), do: {state, [:refresh, {:notify, :info, message}]}
  defp effect(state, {:notify, level, message}), do: {state, [{:notify, level, message}]}

  # The step the user went into in the editor (`select_step/2`).
  defp effect(state, {:step, id}), do: {put_in(state.parallel.step, id), []}

  # The editor's preview selector: the flow previews on the same choice.
  defp effect(state, {:preview, choice}), do: {state, [{:preview, choice}]}

  defp effect(state, {:version_restored, true}),
    do: {state, [:refresh, {:notify, :info, "Version restored successfully"}]}

  defp effect(state, {:version_restored, false}),
    do: {state, [{:notify, :error, "Failed to restore version"}]}

  # Anything else `PipelineEditorHost` answers (one added since) is not
  # handled here: a warning, so a new one is noticed.
  defp effect(state, other) do
    Logger.warning(
      "Pipeline flow: the Parallel editor's #{inspect(other, limit: 10)} is not handled"
    )

    {state, []}
  end

  # A request's draft says where it was saved: nothing of it is live.
  defp saved_message(state, action) do
    FlowRequestDraft.saved_message(state) ||
      PipelineEditorHost.saved_message(action, state.tenant_id)
  end
end
