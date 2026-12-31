defmodule AlterneraWeb.PipelinesLive.FlowTests do
  @moduledoc """
  The flow's **Tests** mode (`FlowState`'s `details_tab: :tests`): the
  pipeline's tests (`Testing.PipelineTest`) beside the diagram, each with
  the result of its run here and its latest stored one, and the run of
  the test picked drawn on the canvas as Configuration draws its preview:
  an outcome on every step that ran, the rest faded (`outcomes/1`), the
  test's own outcome on the Response end.

  The enabled tests run as the editor's **Run all** runs them
  (`PipelineTests.run/3`): against the user's draft when the flow draws
  one (the draft in place of the saved pipeline among the tenant's), else
  against the saved pipelines; dry, nothing stored. On a request's draft
  (`FlowRequestDraft`) they run on that request's drafts, the pipeline's own
  tests beside those the draft holds. A run goes off the
  host's process (`take_run/1` hands the host a function for
  `start_async(:flow_tests, …)`, `ran/2` takes its result): the page and
  the Workbench tab each start it. The tests run when Tests is shown and
  whenever the drawn pipeline changes, on any tab while a draft is drawn
  (a draft edit here, in the editor or by an agent), keyed by what was
  drawn (`ran_for`), so the Tests tab's failing count follows the draft;
  without a draft the stored runs give it (`take_run/1`); **Run
  again** runs them anyway. A result from a run a newer one replaced is
  dropped (`generation`).

  The whole list stays in memory, for the run, `failing/1` and the picked
  test; only the rows drawn are paged (`shown/2`), 20 a page, oldest first
  (`tests_page`, in the flow page's address as `pipelines_tests_page`).

  The test being edited, `tests.editing`, is `FlowTestEditing`'s.

  One test is always picked while there are tests, on any page: the one
  held, else the first on the page; after a delete the next one (`reload/2`).
  Paging leaves the pick alone. `viewing` is its state for the details
  column, read-only (`FlowTestSidebar`), where a node's click shows that
  node's part of the test. A step's own details are not shown in Tests; the
  Configuration tab has them.

  Each step's outcomes come from the run's `pipeline_steps`
  (`Pipelines.TestRun`), by pipeline: this pipeline's and, with the
  wrappers drawn, each wrapper's.
  """

  require Logger

  alias Alternera.MaskingAccess
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTests
  alias AlterneraWeb.PipelinesLive.FlowExecutions
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.FlowTestActions
  alias AlterneraWeb.PipelinesLive.FlowTestEditing
  alias AlterneraWeb.PipelinesLive.FlowTestProves
  alias AlterneraWeb.PipelinesLive.TestsPanel
  alias AlterneraWeb.Workbench.PipelineTestEditorItem, as: Item

  @per_page 20
  @page_param "pipelines_tests_page"

  @type t :: %{
          list: [PipelineTest.t()],
          saved: %{String.t() => map()},
          results: %{String.t() => map()},
          running?: boolean(),
          selected: String.t() | nil,
          viewing: map() | nil,
          scope: term(),
          generation: non_neg_integer(),
          ran_for: term(),
          masked?: boolean(),
          layout: :canvas | :text | :parallel,
          panel: :selection | :test,
          error: String.t() | nil,
          editing: map() | nil
        }

  @doc "The rows of a page."
  @spec per_page() :: pos_integer()
  def per_page, do: @per_page

  @doc "The address's parameter for the page; `\"\"` for the first, which it drops."
  @spec url_params(FlowState.t()) :: %{String.t() => String.t()}
  def url_params(%{tests_page: page}),
    do: %{@page_param => if(page > 1, do: to_string(page), else: "")}

  @doc "The page the address names, on the flow page."
  @spec put_params(FlowState.t(), map()) :: FlowState.t()
  def put_params(state, params),
    do: change_page(state, FlowExecutions.parse_page(params[@page_param]))

  @doc "Shows `page`, the last one holding a row at most once the tests are read."
  @spec change_page(FlowState.t(), pos_integer()) :: FlowState.t()
  def change_page(state, page), do: clamp_page(%{state | tests_page: page})

  @doc "The page holding test `id`, shown; a test not listed changes nothing."
  @spec show_test(FlowState.t(), term()) :: FlowState.t()
  def show_test(%{tests: %{list: list}} = state, id) do
    case Enum.find_index(list, &(&1.id == id)) do
      nil -> state
      index -> %{state | tests_page: div(index, @per_page) + 1}
    end
  end

  def show_test(state, _id), do: state

  defp clamp_page(%{tests: %{list: list}, tests_page: page} = state) do
    last = max(div(length(list) + @per_page - 1, @per_page), 1)
    %{state | tests_page: min(page, last)}
  end

  defp clamp_page(state), do: state

  @doc "What the list draws of `tests` at `page`: `rows` and `has_next?`."
  @spec shown(map(), pos_integer()) :: %{rows: [PipelineTest.t()], has_next?: boolean()}
  def shown(%{list: list}, page) do
    %{
      rows: Enum.slice(list, (page - 1) * @per_page, @per_page),
      has_next?: page * @per_page < length(list)
    }
  end

  @doc """
  The tests read for the flow's pipeline, with their latest stored
  results, when Tests is first shown; read once until `reload/2`.
  `memberships` as in `reload/3`.
  """
  @spec ensure(FlowState.t(), term(), [struct()] | nil) :: FlowState.t()
  def ensure(state, user, memberships \\ nil)
  def ensure(%{tests: %{}} = state, _user, _memberships), do: state
  def ensure(state, user, memberships), do: reload(state, user, memberships)

  @doc """
  The Tests tab's counts read again: each test's pending updates and the
  latest stored run, after a verdict, a staleness check or a stored run
  anywhere (`{:pipeline_test_updates_changed}`,
  `{:pipeline_test_staleness_complete, _, _}`, `{:pipeline_test_run, _, _}`
  on `"pipeline_tests:<tenant>"`). The list, the pick and a run under way
  stay. A flow whose tests were not read yet is left as it is.
  """
  @spec refresh_counts(FlowState.t()) :: FlowState.t()
  def refresh_counts(%{tests: %{list: [_ | _] = list} = tests} = state) do
    tenant_id = state.tenant_id

    tests =
      Map.merge(tests, %{
        updates: PipelineTests.update_counts(Enum.map(list, &to_string(&1.id)), tenant_id),
        saved: latest_results(state)
      })

    %{state | tests: live_only(tests, state)}
  end

  def refresh_counts(state), do: state

  @doc """
  Whether a pipeline-test event concerns this flow's Tests counts. A
  staleness check names its test, and only a check of one of this flow's
  tests does (a scheduled scan sends one per test of the tenant); a
  verdict or a stored run, which a person starts, always does.
  """
  @spec concerns?(FlowState.t(), tuple()) :: boolean()
  def concerns?(%{tests: %{list: list}}, {:pipeline_test_staleness_complete, test_id, _result}),
    do: Enum.any?(list, &(to_string(&1.id) == to_string(test_id)))

  def concerns?(_state, {:pipeline_test_staleness_complete, _test_id, _result}), do: false
  def concerns?(_state, _event), do: true

  @doc """
  The tests read again (a test saved or removed meanwhile), keeping what was
  picked. `memberships` is the mount's (`:mount_memberships`), for the
  masking scope and the write check while the page mounts; anything later
  passes none and reads the membership again.
  """
  @spec reload(FlowState.t(), term(), [struct()] | nil) :: FlowState.t()
  def reload(state, user, memberships \\ nil) do
    %{pipeline: pipeline, tenant_id: tenant_id} = state
    before = Map.get(state, :tests) || %{}

    {list, error} =
      case read_tests(state, user) do
        {:ok, tests} ->
          {Enum.sort_by(tests, &order(state, &1)), nil}

        {:error, error} ->
          Logger.error(
            "Pipeline flow: could not read the tests of pipeline #{pipeline.id}: #{inspect(error)}"
          )

          {[], "The pipeline's tests could not be read."}
      end

    selected = kept_pick(before, list, Map.get(state, :tests_page, 1))
    scope = MaskingAccess.scope(user, tenant_id, memberships)

    %{
      state
      | tests:
          %{
            list: list,
            saved: latest_results(state),
            # The tests open requests hold for this pipeline.
            requests: request_tests(state, user),
            proves: FlowTestProves.read(state, list, user),
            proving: nil,
            results: Map.get(before, :results, %{}),
            running?: Map.get(before, :running?, false),
            selected: selected,
            viewing: nil,
            scope: scope,
            generation: Map.get(before, :generation, 0),
            ran_for: Map.get(before, :ran_for),
            masked?: scope != :unmasked,
            layout: Map.get(before, :layout, :canvas),
            panel: Map.get(before, :panel, :selection),
            error: error,
            editing: still_editing(before[:editing], list, error)
          }
          # Accept, delete, history, the stored run, the schedule, staleness.
          |> Map.merge(
            FlowTestActions.extras(
              to_string(pipeline.id),
              list,
              before,
              user,
              tenant_id,
              memberships
            )
          )
          |> live_only(state)
    }
    |> clamp_page()
    |> view_picked()
  end

  # The schedule and the staleness updates are the pipeline's: not on a
  # request's draft. A closed request's tests are read only, as its draft is.
  defp live_only(tests, state) do
    if FlowRequestDraft.draft?(state) do
      Map.merge(tests, %{
        schedule: nil,
        updates: %{},
        staleness?: false,
        can_write?: Map.get(tests, :can_write?, false) and FlowRequestDraft.open?(state)
      })
    else
      tests
    end
  end

  # The pipeline's tests; on a request's draft those the draft holds too.
  defp read_tests(%{pipeline: pipeline, tenant_id: tenant_id} = state, user) do
    opts = [actor: user, tenant: tenant_id]

    with {:ok, tests} <- PipelineTest.list_for_pipeline(pipeline.id, opts) do
      case FlowRequestDraft.row(state) do
        nil ->
          {:ok, tests}

        draft ->
          with {:ok, held} <- PipelineTest.list_for_requests(pipeline.id, opts),
               do: {:ok, Enum.filter(held, &(&1.request_draft_id == draft.id)) ++ tests}
      end
    end
  end

  # Oldest first, a request's own before the pipeline's.
  defp order(state, test),
    do: {not own?(state, test), DateTime.to_unix(test.inserted_at, :microsecond), test.id}

  defp latest_results(%{pipeline: pipeline, tenant_id: tenant_id} = state) do
    draft = FlowRequestDraft.row(state)
    PipelineTests.latest_results([to_string(pipeline.id)], tenant_id, draft && draft.id)
  end

  @doc """
  Whether `test` is the shown flow's to change: any of the pipeline's on
  the pipeline, and on a request's draft those the draft holds. The
  pipeline's own run there too, but are changed on the pipeline.
  """
  @spec own?(FlowState.t(), PipelineTest.t()) :: boolean()
  def own?(state, test) do
    case FlowRequestDraft.row(state) do
      nil -> true
      draft -> test.request_draft_id == draft.id
    end
  end

  # The tests the open requests' drafts of this pipeline hold, each with its
  # last stored result, by request; none on a draft, which lists its own.
  defp request_tests(%{versions: %{drafts: [_ | _] = drafts}} = state, user) do
    %{pipeline: pipeline, tenant_id: tenant_id} = state

    with false <- FlowRequestDraft.draft?(state),
         {:ok, tests} <-
           PipelineTest.list_for_requests(pipeline.id, actor: user, tenant: tenant_id) do
      by_draft = Enum.group_by(tests, & &1.request_draft_id)

      for %{draft: %{id: id}, request: request} <- drafts, held = by_draft[id] do
        results = PipelineTests.latest_results([to_string(pipeline.id)], tenant_id, id)
        %{request: request, tests: Enum.map(held, &{&1, results[&1.id]})}
      end
    else
      true ->
        []

      {:error, error} ->
        Logger.error(
          "Pipeline flow: the requests' tests of #{pipeline.id} were not read: #{inspect(error)}"
        )

        []
    end
  end

  defp request_tests(_state, _user), do: []

  @doc """
  The requests' tests read again, after a request's draft changed; nothing
  while Tests was not read yet.
  """
  @spec refresh_requests(FlowState.t(), term()) :: FlowState.t()
  def refresh_requests(%{tests: %{} = tests} = state, user),
    do: %{state | tests: Map.put(tests, :requests, request_tests(state, user))}

  def refresh_requests(state, _user), do: state

  # One test is always picked: the one held, the next one after it when it
  # was deleted (the last when it was the last), else the first on the page.
  defp kept_pick(_before, [], _page), do: nil

  defp kept_pick(before, list, page) do
    held = before[:selected]

    cond do
      Enum.any?(list, &(&1.id == held)) ->
        held

      held ->
        index = Enum.find_index(before[:list] || [], &(&1.id == held)) || 0
        (Enum.at(list, index) || List.last(list)).id

      true ->
        (Enum.at(list, (page - 1) * @per_page) || hd(list)).id
    end
  end

  # What the details column draws of the test picked, read-only
  # (`FlowTestEditing.shown/1`): masked once here, not on each render.
  defp view_picked(%{tests: %{selected: nil} = tests} = state) do
    selected = if match?(%{kind: :test_end}, state.selected), do: nil, else: state.selected
    %{state | tests: %{tests | viewing: nil}, selected: selected}
  end

  defp view_picked(%{tests: tests} = state) do
    test = Enum.find(tests.list, &(&1.id == tests.selected))
    viewing = Item.view(test, state.pipeline, state.tenant_id, tests.scope)
    %{state | tests: %{tests | viewing: viewing}}
  end

  # The test being edited (`FlowTestEditing`), unless it was deleted.
  defp still_editing(%{test: %{id: id}} = editing, list, nil),
    do: if(Enum.any?(list, &(&1.id == id)), do: editing)

  defp still_editing(editing, _list, _error), do: editing

  @doc """
  A run to start, when one is due: `{state, fun}` with the state marked
  running, or `{state, nil}`. Due when the pipeline has enabled tests and
  what is drawn is not what they last ran against: on Tests always, on
  any other tab while a draft is drawn, so an edit in Configuration, the
  user's or an agent's, updates the Tests tab's failing count without the
  tab being shown. Off Tests without a draft the stored runs describe the
  saved pipeline already, so nothing runs (a flow opened to look, a
  Workbench tab, a drawing read only), and the results of a draft that is
  gone are dropped for them.
  """
  @spec take_run(FlowState.t()) :: {FlowState.t(), (-> {integer(), map()}) | nil}
  def take_run(%{details_tab: tab, tests: %{} = tests} = state) when tab != :tests do
    cond do
      changed_draft?(state) ->
        run_due(state, tests)

      tests.results == %{} and tests.ran_for == nil ->
        {state, nil}

      # A run still going for the draft that went is dropped when it ends.
      true ->
        {%{
           state
           | tests: %{
               tests
               | results: %{},
                 ran_for: nil,
                 running?: false,
                 generation: tests.generation + 1
             }
         }, nil}
    end
  end

  def take_run(%{tests: %{} = tests} = state), do: run_due(state, tests)

  def take_run(state), do: {state, nil}

  # A draft with unsaved changes drawn: one without draws the saved pipeline.
  defp changed_draft?(%{draft: %{dirty?: true}}), do: true
  defp changed_draft?(_state), do: false

  defp run_due(state, tests) do
    enabled = Enum.filter(tests.list, & &1.enabled)
    fingerprint = fingerprint(state)

    if enabled != [] and tests.ran_for != fingerprint and not FlowState.historical?(state) do
      generation = tests.generation + 1
      tenant_id = state.tenant_id
      draft = draft_pipeline(state)
      request_draft = FlowRequestDraft.row(state)

      fun = fn ->
        opts =
          case {draft, request_draft} do
            {nil, nil} ->
              []

            {nil, request_draft} ->
              [pipelines: PipelineTests.tenant_pipelines(tenant_id, request_draft)]

            {draft, request_draft} ->
              pipelines = PipelineTests.tenant_pipelines(tenant_id, request_draft)
              [pipelines: TestsPanel.draft_pipelines(pipelines, draft)]
          end

        {generation, Map.new(enabled, &{&1.id, PipelineTests.run(&1, tenant_id, opts)})}
      end

      tests = %{tests | running?: true, generation: generation, ran_for: fingerprint, error: nil}
      {%{state | tests: tests}, fun}
    else
      {state, nil}
    end
  end

  @doc "The user's draft as a test run takes it, when the flow draws one."
  @spec draft_pipeline(FlowState.t()) :: map() | nil
  def draft_pipeline(%{draft: %{}, drawn_from: drawn, pipeline: pipeline}),
    do: Map.put(drawn, :id, pipeline.id)

  def draft_pipeline(_state), do: nil

  # What the tests ran against: the pipeline as drawn.
  defp fingerprint(state) do
    draft = FlowRequestDraft.row(state)
    :erlang.phash2({state.draft != nil, state.drawn_from, draft && draft.updated_at})
  end

  @doc "The `:flow_tests` run's result, from the host's `handle_async/3`."
  @spec ran(FlowState.t(), {:ok, {integer(), map()}} | {:exit, term()}) :: FlowState.t()
  def ran(%{tests: %{generation: generation} = tests} = state, {:ok, {generation, results}}),
    do: %{state | tests: %{tests | results: results, running?: false}}

  def ran(%{tests: %{}} = state, {:ok, {_older, _results}}) do
    Logger.info("Pipeline flow: dropped test results of #{state.pipeline.id} from an earlier run")
    state
  end

  def ran(%{tests: %{} = tests} = state, {:exit, reason}) do
    Logger.error(
      "Pipeline flow: the tests of #{state.pipeline.id} did not run: #{inspect(reason)}"
    )

    %{
      state
      | tests: %{tests | running?: false, ran_for: nil, error: "The tests could not be run."}
    }
  end

  def ran(state, _result), do: state

  @doc """
  A run left marked running by a host that went away before its result
  came (a Workbench tab switched away from): run again when shown.
  """
  @spec resume(FlowState.t()) :: FlowState.t()
  def resume(%{tests: %{running?: true} = tests} = state),
    do: %{state | tests: %{tests | running?: false, ran_for: nil}}

  def resume(state), do: state

  @doc "Drops test `id`'s run here: it no longer says anything about the test as saved."
  @spec forget_result(FlowState.t(), String.t()) :: FlowState.t()
  def forget_result(%{tests: %{} = tests} = state, id),
    do: %{state | tests: %{tests | results: Map.delete(tests.results, id)}}

  @doc """
  The tests of a tab shown again read afresh, and run again at the next
  `take_run/1`: one may have been changed elsewhere meanwhile, in the review.
  """
  @spec reread(FlowState.t(), term()) :: FlowState.t()
  def reread(%{tests: %{} = tests} = state, user) do
    %{state | tests: %{tests | results: %{}, ran_for: nil}} |> reload(user)
  end

  def reread(state, _user), do: state

  @doc "Runs the tests again at the next `take_run/1`."
  @spec run_again(FlowState.t()) :: FlowState.t()
  def run_again(%{tests: %{} = tests} = state), do: %{state | tests: %{tests | ran_for: nil}}
  def run_again(state), do: state

  @doc """
  Tests, shown with test `id` picked on its page: a link to one test
  (`FlowComponents.flow_path/3`'s `test:`, `?pipeline_test=` on the flow
  page: a test just saved from an execution elsewhere).
  An id that is not one of the pipeline's tests leaves the first picked.
  A flow that has no Tests (a new pipeline, an earlier revision:
  `FlowState.show_details_tab/3` stays where it is) is left as it was.
  """
  @spec open_test(FlowState.t(), String.t(), term()) :: FlowState.t()
  def open_test(state, id, user) do
    state =
      if state.details_tab == :tests,
        do: reload(state, user),
        else: FlowState.show_details_tab(state, "tests", user)

    if state.details_tab == :tests,
      do: state |> show_test(id) |> pick(id),
      else: state
  end

  @doc "Picks the test whose run the canvas draws (nil: none); a step's details close."
  @spec pick(FlowState.t(), String.t() | nil) :: FlowState.t()
  def pick(%{tests: %{} = tests} = state, id) do
    if Enum.any?(tests.list, &(&1.id == id)) do
      view_picked(%{state | tests: %{tests | selected: id}})
    else
      Logger.warning("Pipeline flow: test #{inspect(id)} is not one of #{state.pipeline.id}'s")
      state
    end
  end

  def pick(state, _id), do: state

  @doc "Shows the test on the diagram, as text or in columns (`FlowTestEditing.layout/1`)."
  @spec show_layout(FlowState.t(), :canvas | :text | :parallel) :: FlowState.t()
  def show_layout(%{tests: %{} = tests} = state, layout),
    do: %{state | tests: %{tests | layout: layout}}

  def show_layout(state, _layout), do: state

  @doc """
  Whether the details column has two tabs: something picked on the canvas
  that is a part of the test (a step, Match, an end), and **Test**, the
  test's own part with its last run and its timings, a click away from
  anything picked. Picking the pipeline shows the test's part already, so
  it has none.
  """
  @spec tabs?(FlowState.t()) :: boolean()
  def tabs?(%{details_tab: :tests, tests: %{}} = state),
    do:
      FlowTestEditing.shown(state) != nil and FlowTestEditing.layout(state) == :canvas and
        FlowTestEditing.section(state).kind != :test

  def tabs?(_state), do: false

  @doc "Whether the Test tab is the one shown (`tabs?/1`)."
  @spec test_tab?(FlowState.t()) :: boolean()
  def test_tab?(state), do: tabs?(state) and Map.get(state.tests, :panel) == :test

  @doc ~s{Shows the details column's `"test"` or `"selection"` tab (`tabs?/1`).}
  @spec show_panel(FlowState.t(), String.t()) :: FlowState.t()
  def show_panel(%{tests: %{} = tests} = state, panel) when panel in ["selection", "test"],
    do: %{state | tests: Map.put(tests, :panel, String.to_existing_atom(panel))}

  def show_panel(state, _panel), do: state

  @doc "A pick on the diagram in Tests shows its part's tab."
  @spec show_selection(FlowState.t()) :: FlowState.t()
  def show_selection(%{tests: %{} = tests} = state),
    do: %{state | tests: Map.put(tests, :panel, :selection)}

  def show_selection(state), do: state

  @doc "The picked test and its result here (nil until it ran), or nil."
  @spec picked(FlowState.t()) :: {PipelineTest.t(), map() | nil} | nil
  def picked(%{tests: %{selected: id} = tests}) when is_binary(id) do
    case Enum.find(tests.list, &(&1.id == id)) do
      nil -> nil
      test -> {test, Map.get(tests.results, id)}
    end
  end

  def picked(_state), do: nil

  @doc """
  The run the flow draws: the last Run of the test being edited
  (`FlowTestEditing`), else the picked test's here. nil before either.
  """
  @spec shown_run(FlowState.t()) :: map() | nil
  def shown_run(state) do
    case {FlowTestEditing.editing(state), picked(state)} do
      {%{last_run: %{result: result}}, _picked} -> result
      {_editing, {_test, result}} -> result
      {_editing, nil} -> nil
    end
  end

  @doc """
  The picked test's run as `FlowState.outcomes/1` draws it: the steps of
  each pipeline that ran, under its scope (`""` for this pipeline,
  `"w<n>:"` for a drawn wrapper). A pipeline the run did not reach has no
  scope, so its steps are not faded.
  """
  @spec scope_runs(FlowState.t()) :: %{String.t() => [map()]}
  def scope_runs(state) do
    case shown_run(state) do
      %{observed: %{pipeline_steps: by_pipeline}} ->
        frames =
          [{"", state.pipeline} | Enum.map(state.wrappers, &{&1.scope <> ":", &1.pipeline})]

        for {prefix, pipeline} <- frames,
            steps = Map.get(by_pipeline, to_string(pipeline.id)),
            is_list(steps),
            into: %{},
            do: {prefix, steps}

      _none ->
        %{}
    end
  end

  @doc "How many enabled tests fail (stopped matching and the like too): `failing_ids/1`."
  @spec failing(FlowState.t()) :: non_neg_integer()
  def failing(%{tests: %{} = tests}), do: length(failing_ids(tests))
  def failing(_state), do: 0

  @stored_failure [:failed, :stopped_matching, :answered_by_another, :error]

  @doc """
  The enabled tests that fail: in their run here, or, with none here yet, in
  their latest stored run.
  """
  @spec failing_ids(map()) :: [String.t()]
  def failing_ids(%{list: list, results: results, saved: saved}) do
    for %{enabled: true, id: id} <- list, failing?(results[id], saved[id]), do: id
  end

  def failing_ids(_tests), do: []

  defp failing?(nil, %{outcome: outcome}), do: outcome in @stored_failure
  defp failing?(nil, nil), do: false
  defp failing?(%{outcome: outcome}, _saved), do: outcome not in [:passed, :disabled]
end
