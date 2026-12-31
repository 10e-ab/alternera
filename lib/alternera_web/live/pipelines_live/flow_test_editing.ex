defmodule AlterneraWeb.PipelinesLive.FlowTestEditing do
  @moduledoc """
  The test being edited on the flow (`FlowTestSidebar`): `tests.editing`,
  the state the Workbench's test tab keeps (`PipelineTestEditorItem.load/2`)
  and a little of its own:

    * `session`: this opening's number. It names the component and every
      message it sends, so a run or a change of a test left behind reaches
      nobody;
    * `pending`: what the user asked for while `close_warning` asks about
      the unsaved draft.

  The page and the Workbench's flow tab both keep it in their flow state and
  pass the component's messages to `message/4`. Nothing here writes to the
  pipeline or its draft; a Run takes the same draft of the pipeline as the
  Tests tab's (`owner_draft/1`).

  ## The unsaved guard

  With unsaved changes, Close, a pick of another test, another flow tab,
  and closing the Workbench's tab
  (`request_close/1`) ask first, in the test's bar, as the Workbench's test
  tab asks: Keep editing (`stay/1`), or Discard and close (`discard/2`),
  which goes on with what was asked. Without unsaved changes they go ahead:
  a pick edits the test picked, anything else ends the editing. Leaving
  the page altogether is the `UnsavedGuard` hook's (`FlowTestSidebar`).

  ## Layouts

  Editing happens on the diagram: its nodes carry the test's facts, and a
  click on one shows that node's part of the test in the details column
  (`section/1`). Tests never shows the pipeline, so **Parallel** and **Text**
  there are the test's own (`layout/1`), and the pipeline's are left for them
  on the way in (`FlowState.show_details_tab/3`): Text is the test as YAML
  (`PipelineTestText`), Parallel the test in columns, its steps a list
  (`step_rows/1`) where a click opens the node's part as on the diagram. Both
  stand in the diagram's place, read-only for a test looked at, and for one
  edited on the draft the diagram's column edits, so going between them asks
  nothing. The pick is `tests.layout`, not the flow's layout, and it is not in
  the address: a reload shows the diagram.
  """

  require Logger

  alias Alternera.Testing.PipelineTest
  alias AlterneraWeb.PipelinesLive.Editor
  alias AlterneraWeb.PipelinesLive.FlowEditing
  alias AlterneraWeb.PipelinesLive.FlowGraph
  alias AlterneraWeb.PipelinesLive.FlowParallel
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.FlowTestActions
  alias AlterneraWeb.PipelinesLive.FlowTestFacts
  alias AlterneraWeb.PipelinesLive.FlowTests
  alias AlterneraWeb.Workbench.PipelineTestEditorItem, as: Item

  @doc "The state of the test being edited, or nil."
  @spec editing(FlowState.t()) :: map() | nil
  def editing(%{tests: %{editing: %{} = editing}}), do: editing
  def editing(_state), do: nil

  @doc """
  What the details column draws in Tests: the test being edited, else the
  test picked, read-only. Nil with no tests.
  """
  @spec shown(FlowState.t()) :: map() | nil
  def shown(%{details_tab: :tests, tests: %{} = tests} = state) do
    editing(state) || tests[:viewing]
  end

  def shown(_state), do: nil

  @doc "Whether the test is being edited here: one is open, and Tests is shown."
  @spec open?(FlowState.t()) :: boolean()
  def open?(%{details_tab: :tests} = state), do: editing(state) != nil
  def open?(_state), do: false

  @doc "How Tests draws the test shown: on the diagram, as text or in columns."
  @spec layout(FlowState.t()) :: :canvas | :text | :parallel
  def layout(%{tests: %{layout: layout}} = state),
    do: if(shown(state), do: layout, else: :canvas)

  def layout(_state), do: :canvas

  @doc """
  The steps a test can name, for Parallel: `path`, `title`, `open?` (the one
  whose part is shown) and `facts` (`FlowTestFacts`), in the flow's order.
  """
  @spec step_rows(FlowState.t()) :: [map()]
  def step_rows(state) do
    facts = FlowTestFacts.build(state)
    open = state.selected && state.selected.path

    for frame <- FlowState.frames(state),
        node <- FlowGraph.all_nodes(frame.flow),
        %{kind: :step, title: title} <- [section(%{state | selected: node})] do
      %{path: node.path, title: title, open?: node.path == open, facts: facts[node.path] || []}
    end
  end

  @doc "Whether the open test has unsaved changes."
  @spec dirty?(FlowState.t()) :: boolean()
  def dirty?(state) do
    case editing(state) do
      nil -> false
      editing -> Item.dirty?(editing)
    end
  end

  @doc "Whether the question asked is about closing the Workbench's tab."
  @spec closing_tab?(FlowState.t()) :: boolean()
  def closing_tab?(state), do: match?(%{pending: :close_tab}, editing(state))

  @doc "The test `id` of the pipeline, opened for editing and picked."
  @spec open(FlowState.t(), String.t(), term()) :: FlowState.t()
  def open(%{tests: %{list: list}} = state, id, user) do
    test = Enum.find(list, &(&1.id == id))

    cond do
      test == nil ->
        Logger.warning("Pipeline flow: test #{inspect(id)} is not one of #{state.pipeline.id}'s")
        state

      # The pipeline's own test on a request's draft: shown, not changed.
      not FlowTests.own?(state, test) ->
        FlowTests.pick(state, id)

      true ->
        state |> FlowEditing.stand_down() |> read(id, user) |> FlowTests.pick(id)
    end
  end

  def open(state, _id, _user), do: state

  @doc "A new test of the pipeline, or of the request's draft shown, opened for editing."
  @spec new(FlowState.t(), term()) :: FlowState.t()
  def new(state, user) do
    query = Item.new_query(state.pipeline.id, FlowRequestDraft.row(state))
    state |> FlowEditing.stand_down() |> read("new?" <> query, user) |> Map.put(:selected, nil)
  end

  defp read(state, id, user) do
    case Item.load(id, %{current_user: user, tenant_id: state.tenant_id}) do
      {:ok, loaded} ->
        put(
          state,
          Map.merge(loaded, %{session: System.unique_integer([:positive]), pending: nil})
        )

      {:error, reason} ->
        Logger.warning("Pipeline flow: could not open test #{inspect(id)}: #{reason}")
        FlowTestActions.tell(state, :error, "The test could not be opened.")
    end
  end

  @doc "Done: the editing ends, asking first with unsaved changes."
  @spec close(FlowState.t(), term()) :: FlowState.t()
  def close(state, user), do: leave(state, :close, user)

  @doc "Picks test `id`; while another is being edited, the editing follows the pick."
  @spec pick(FlowState.t(), String.t(), term()) :: FlowState.t()
  def pick(state, id, user) do
    case editing(state) do
      nil -> FlowTests.pick(state, id)
      %{test: %{id: ^id}} -> state
      _other -> leave(state, {:pick, id}, user)
    end
  end

  @doc "Shows the flow's tab `tab`, ending the editing."
  @spec show_tab(FlowState.t(), String.t(), term()) :: FlowState.t()
  def show_tab(state, tab, user) do
    if open?(state) and tab != "tests",
      do: leave(state, {:tab, tab}, user),
      else: FlowState.show_details_tab(state, tab, user)
  end

  @doc """
  Opens the pipeline's settings (the Summary's Settings card, `FlowSummary`).
  Tests and Alerts have no place for them, so Configuration is shown first,
  unless a test being edited has something to ask before it is left.
  """
  @spec open_settings(FlowState.t(), term()) :: FlowState.t()
  def open_settings(%{details_tab: tab} = state, user) when tab in [:tests, :alerts] do
    case show_tab(state, "configuration", user) do
      %{details_tab: ^tab} = stayed -> stayed
      shown -> open_settings(shown, user)
    end
  end

  def open_settings(state, user), do: FlowState.select(state, "pipeline", user)

  @doc """
  Sets the layout. In Tests it says how the test shows, and the pipeline's own
  layout is not touched.
  """
  @spec set_layout(FlowState.t(), String.t(), term()) :: FlowState.t()
  def set_layout(state, layout, user) do
    case {state.details_tab, layout} do
      {:tests, "text"} -> FlowTests.show_layout(state, :text)
      {:tests, "parallel"} -> FlowTests.show_layout(state, :parallel)
      {:tests, _canvas} -> FlowTests.show_layout(state, :canvas)
      _other -> FlowParallel.set_layout(state, layout, user)
    end
  end

  @doc "The Workbench's tab closing: `:close`, or `{:ask, state}` with the question."
  @spec request_close(FlowState.t()) :: :close | {:ask, FlowState.t()}
  def request_close(state),
    do: if(dirty?(state), do: {:ask, ask(state, :close_tab)}, else: :close)

  @doc "Keep editing: the question goes away, and what was asked with it."
  @spec stay(FlowState.t()) :: FlowState.t()
  def stay(state) do
    case editing(state) do
      nil -> state
      editing -> put(state, %{editing | close_warning: false, pending: nil, running: false})
    end
  end

  @doc "Discard and close: the draft goes, and what was asked goes ahead."
  @spec discard(FlowState.t(), term()) :: FlowState.t()
  def discard(state, user) do
    case editing(state) do
      nil -> state
      %{pending: pending} -> state |> put(nil) |> continue(pending, user)
    end
  end

  defp leave(state, action, user) do
    if dirty?(state),
      do: ask(state, action),
      else: state |> put(nil) |> continue(action, user)
  end

  defp ask(state, action) do
    put(state, %{editing(state) | close_warning: true, pending: action})
  end

  defp continue(state, {:pick, id}, user), do: open(state, id, user)
  defp continue(state, {:tab, tab}, user), do: FlowState.show_details_tab(state, tab, user)
  defp continue(state, _closed, _user), do: state

  # What a test read again keeps of the editing.
  @kept [:session, :pending, :active_tab, :last_run]

  @doc """
  The test `id`, open for editing, read again after a change made beside
  the editing (Accept new result) when it was stored since it was read
  (`Item.reread/4`): with nothing unsaved the editor takes it; with unsaved
  changes the draft stays and the editor says the test changed elsewhere,
  offering to read it again or keep the changes.
  """
  @spec reread(FlowState.t(), String.t(), term()) :: FlowState.t()
  def reread(state, id, user) do
    case editing(state) do
      %{test: %PipelineTest{id: ^id}} = editing ->
        put(state, Item.reread(editing, user, state.tenant_id, @kept))

      _other ->
        state
    end
  end

  @doc """
  The test open for editing read again (`reread/3`) after its tests were
  (`FlowTests.reread/2`: the test review closed, the tab shown again): a
  verdict or a write elsewhere may have changed it.
  """
  @spec reread_open(FlowState.t(), term()) :: FlowState.t()
  def reread_open(state, user) do
    case editing(state) do
      %{test: %PipelineTest{id: id}} when is_binary(id) -> reread(state, id, user)
      _other -> state
    end
  end

  @doc """
  The tests of a request's draft that went into its pipeline, for the
  pipeline's own flow: the test open for editing stays open, as one of the
  pipeline's. The draft's results are not the pipeline's.
  """
  @spec of_pipeline(FlowState.t(), term()) :: map()
  def of_pipeline(%{tests: tests} = state, user) do
    editing = Item.of_pipeline(editing(state), user, state.tenant_id, @kept)

    Map.merge(tests, %{
      editing: editing,
      results: %{},
      running?: false,
      ran_for: nil,
      generation: tests.generation + 1
    })
  end

  @doc """
  A message of the component opened as `session`; one of an opening since
  left is dropped.
  """
  @spec message(FlowState.t(), integer(), term(), term()) :: FlowState.t()
  def message(state, session, message, user) do
    case editing(state) do
      %{session: ^session} = editing -> take(state, editing, message, user)
      _other -> state
    end
  end

  defp take(state, editing, {:pte_put, changes}, _user),
    do: put(state, Map.merge(editing, changes))

  # Saved: the list, the pick, its outcome and the run follow, and a new
  # test's page is shown. The editing goes on.
  defp take(state, editing, {:pte_saved, %PipelineTest{} = test}, user) do
    saved = Item.saved(editing, test)

    if FlowParallel.parallel?(state) do
      Phoenix.LiveView.send_update(Editor,
        id: FlowParallel.editor_id(state),
        tests_changed: true
      )
    end

    # The node stays picked; the run the flow draws is the one that follows.
    state
    |> put(%{saved | last_run: nil})
    |> FlowTests.reload(user)
    |> FlowTests.pick(test.id)
    |> FlowTests.show_test(test.id)
    |> FlowTests.forget_result(test.id)
    |> FlowTests.run_again()
    |> FlowTestActions.tell(:info, "Saved test #{test.name}.")
  end

  @doc """
  What the node picked has of the test, for the details column:

    * `%{kind: :test}`, with nothing picked;
    * `%{kind: :request}` or `%{kind: :response}`, the flow's ends;
    * `%{kind: :step, pipeline_id, step_id, plugin, upstream?, title, note}`;
    * `%{kind: :note, title, note}`, a node a test holds nothing of.
  """
  @spec section(FlowState.t()) :: map()
  def section(%{selected: %{kind: :test_end, side: side}}), do: %{kind: side}

  def section(%{selected: %{kind: kind}}) when kind in [:pipeline, :add], do: %{kind: :test}

  def section(%{selected: %{kind: :match}}),
    do: %{kind: :note, title: "Match", note: "A test holds nothing of its own here."}

  def section(%{selected: %{step_id: id} = node} = state) when is_binary(id) do
    if Map.get(node, :continue?),
      do: %{kind: :note, title: node.name, note: "A test holds nothing of its own here."},
      else: step_section(state, node)
  end

  def section(%{selected: %{id: _shown, name: name}}) do
    %{kind: :note, title: name, note: "This step has no id, so a test cannot name it."}
  end

  def section(_state), do: %{kind: :test}

  defp step_section(state, node) do
    {scope, _local} = FlowState.split_scope(node.path)
    plugin = Map.get(node, :plugin)
    upstream? = plugin == "upstream" and node.pivot?

    %{
      kind: :step,
      pipeline_id: to_string(frame_pipeline(state, scope).id),
      step_id: node.step_id,
      plugin: plugin,
      upstream?: upstream?,
      title: node.name,
      note:
        if(upstream?,
          do: "Mock the answer and assert the call.",
          else: "Assert what this step did."
        )
    }
  end

  defp frame_pipeline(state, nil), do: state.pipeline

  defp frame_pipeline(state, scope) do
    state
    |> FlowState.frames()
    |> Enum.find(%{pipeline: state.pipeline}, &(Map.get(&1, :scope) == scope))
    |> Map.fetch!(:pipeline)
  end

  @doc """
  The draft of the pipeline a Run takes, as the test editor wants it: the
  Tests tab's (`FlowTests.draft_pipeline/1`), or nil for the saved pipeline.
  """
  @spec owner_draft(FlowState.t()) :: %{name: String.t(), pipeline: map()} | nil
  def owner_draft(state) do
    case FlowTests.draft_pipeline(state) do
      nil -> nil
      pipeline -> %{name: state.pipeline.name, pipeline: pipeline}
    end
  end

  defp put(%{tests: tests} = state, editing),
    do: %{state | tests: Map.put(tests, :editing, editing)}
end
