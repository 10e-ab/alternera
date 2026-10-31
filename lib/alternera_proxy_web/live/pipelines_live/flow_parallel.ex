defmodule AlterneraProxyWeb.PipelinesLive.FlowParallel do
  @moduledoc """
  The flow's Parallel layout: the pipeline editor's cards
  (`PipelinesLive.Editor`, its sections side by side) in the flow's frame,
  in place of the canvas. Horizontal and Vertical draw the canvas; the
  toolbar's layout switch picks among the three, and its tabs
  (Configuration, Tests, Executions, History) stay: in Parallel, Executions
  and History list in a column beside the editor, which is read-only
  (`can_save?/1`). Tests has a Parallel of its
  own, the test's (`FlowTestEditing.layout/1`), and leaves this one.

  Both hosts of the flow (the page, `PipelinesLive.Flow`, and the
  Workbench tab, `Workbench.PipelineFlowItem`) draw the editor as the
  Pipelines page and the Workbench's editor tab do, with
  `PipelineEditorHost`: its footer (`save_bar`), and its messages
  (`message/3`) as what the host does next. The state is `FlowState`'s
  `parallel`: the host's view of the editor (`host`), the editing session
  it joined (`session`, left when the layout goes back to the canvas or
  the Workbench stops drawing the tab) and the step to bring into view
  (`reveal`). A page closed needs nothing: the session monitors the
  process that joined and drops its client when it goes.

  Parallel is for a saved pipeline as it is now: not a new one (it is
  created on the canvas) nor an earlier revision (read only, drawn).

  The Text layout (`layout: :text`) is the same editor in its text mode
  (`Editor.TextMode`): the pipeline as YAML in place of the cards, the
  preview beside it. Everything here holds for both; `parallel?/1` is
  true for either, `text?/1` for Text alone.
  """

  require Logger

  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxyWeb.Live.Shared.ModalEditorNav
  alias AlterneraProxyWeb.Live.Shared.PipelineEditorHost
  alias AlterneraProxyWeb.PipelinesLive.FlowEditing
  alias AlterneraProxyWeb.PipelinesLive.FlowGraph
  alias AlterneraProxyWeb.PipelinesLive.FlowHistory
  alias AlterneraProxyWeb.PipelinesLive.FlowState

  @reading_note "Read-only on this tab: change the pipeline on Configuration."

  @type t :: %{
          host: PipelineEditorHost.state(),
          session: %{editor_id: String.t(), pid: pid(), client_id: String.t()} | nil,
          reveal: {String.t(), reference()} | nil,
          step: String.t() | nil
        }

  @doc "No editor shown."
  @spec new() :: t()
  def new, do: %{host: PipelineEditorHost.new_state(), session: nil, reveal: nil, step: nil}

  # The layouts that draw the editor, by the name the switch sends.
  @layouts %{"parallel" => :parallel, "text" => :text}

  @doc "Whether the flow draws the editor: its cards (Parallel) or its text (Text)."
  @spec parallel?(map()) :: boolean()
  def parallel?(%{layout: layout}) when layout in [:parallel, :text], do: true
  def parallel?(_state), do: false

  @doc "Whether the flow draws the editor's text (`Editor.TextMode`)."
  @spec text?(map()) :: boolean()
  def text?(%{layout: :text}), do: true
  def text?(_state), do: false

  @doc "Whether Parallel can be picked: a saved pipeline, as it is now."
  @spec available?(map()) :: boolean()
  def available?(state), do: not FlowState.new?(state) and not FlowState.historical?(state)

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
  brought into view; between the two the editor stays in its session;
  back on the canvas the editor's session is left, the draft drawn again,
  and the step last gone into in the editor (`step`) selected.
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
        state = FlowEditing.stop(state)

        text_comparison(%{
          state
          | layout: layout,
            parallel: %{state.parallel | reveal: reveal(state), step: nil}
        })

      true ->
        Logger.warning(
          "Pipeline flow: #{name} refused on #{inspect(state.pipeline.id)}: new or an earlier revision"
        )

        state
    end
  end

  def set_layout(%{layout: layout} = state, "canvas", user) when layout in [:parallel, :text] do
    state
    |> leave()
    |> Map.put(:layout, :canvas)
    |> FlowState.follow_draft(user)
    |> select_step(user)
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

  # The step gone into in the editor, selected on the canvas; one the
  # draft no longer has selects nothing new.
  defp select_step(%{parallel: %{step: id}} = state, user) when is_binary(id) do
    state = put_in(state.parallel.step, nil)

    case FlowGraph.find_by_id(state.flow, id) do
      %{path: path} -> FlowState.select(state, path, user)
      nil -> state
    end
  end

  defp select_step(state, _user), do: state

  @doc """
  Lets go of the editor's editing session: the layout went back to the
  canvas, or the host stopped drawing it. The draft stays.
  """
  @spec leave(map()) :: map()
  def leave(%{parallel: %{session: nil}} = state), do: state

  def leave(%{parallel: parallel} = state) do
    ModalEditorNav.leave(parallel.session)
    %{state | parallel: %{parallel | session: nil, host: PipelineEditorHost.stay(parallel.host)}}
  end

  @doc "The editor component's id: one per pipeline."
  @spec editor_id(map()) :: String.t()
  def editor_id(state), do: "flow-parallel-#{state.pipeline.id}"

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
      pipeline: state.pipeline,
      tenant_id: state.tenant_id,
      current_user: user,
      # Executions and History look at the pipeline: the editor is there to read.
      read_only: not can_save?(state),
      read_only_note: if(can_edit?(state) and not can_save?(state), do: @reading_note),
      new_document_id: nil,
      preview_choice: editor_choice(state.preview_choice),
      opened_is_selection: state.preview_choice == :selected,
      opened_from_exchange_id: state.opened_exchange_id,
      reveal_step: state.parallel.reveal,
      host_tag: host_tag,
      called_drafts: %{},
      dom_prefix: dom_prefix,
      embedded: true,
      text_mode: text?(state),
      force_collapsed: force_collapsed(state.details_tab),
      diff_marks: diff_marks(state)
    }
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
    do: Sessions.key(state.tenant_id, :pipeline, to_string(state.pipeline.id))

  @doc """
  One of the editor's messages (`PipelineEditorHost.message/2`), as the
  flow's next state and what the host does: `{:forward, message}` (a
  `send_update` of the editor with `editing_message:`), `{:notify, level,
  text}` (a toast) and `:refresh` (the pipeline was saved: read it again).
  `:unhandled` for anything else, or while the editor is not drawn.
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
  # (an older render) leaves at once.
  defp effect(state, {:session, editor_id, pid, client_id}) do
    session = %{editor_id: editor_id, pid: pid, client_id: client_id}

    if editor_id == editor_id(state) do
      case state.parallel.session do
        %{pid: previous} = old when previous != pid -> ModalEditorNav.leave(old)
        _same_or_none -> :ok
      end

      {put_in(state.parallel.session, session), []}
    else
      ModalEditorNav.leave(session)
      {state, []}
    end
  end

  defp effect(state, {:forward, _key, message}), do: {state, [{:forward, message}]}

  defp effect(state, {:kept_open, _pipeline}),
    do: {state, [:refresh, {:notify, :info, PipelineEditorHost.saved_message(:updated)}]}

  # Save and close has nothing to close here: the flow stays, saved.
  defp effect(state, {:saved, action, _warnings}),
    do: {state, [:refresh, {:notify, :info, PipelineEditorHost.saved_message(action)}]}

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

  # Anything else `PipelineEditorHost` answers (a new pipeline's
  # `created_open`, which Parallel never draws, or one added since) is
  # not handled here: a warning, so a new one is noticed.
  defp effect(state, other) do
    Logger.warning(
      "Pipeline flow: the Parallel editor's #{inspect(other, limit: 10)} is not handled"
    )

    {state, []}
  end
end
