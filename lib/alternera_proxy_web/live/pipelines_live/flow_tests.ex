defmodule AlterneraProxyWeb.PipelinesLive.FlowTests do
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
  against the saved pipelines; dry, nothing stored. A run goes off the
  host's process (`take_run/1` hands the host a function for
  `start_async(:flow_tests, …)`, `ran/2` takes its result): the page and
  the Workbench tab each start it. The tests run when Tests is shown, and
  again whenever the drawn pipeline changes while it is (a draft edit
  here or in the editor), keyed by what was drawn (`ran_for`); **Run
  again** runs them anyway. A result from a run a newer one replaced is
  dropped (`generation`).

  The whole list stays in memory, for the run, `failing/1` and the picked
  test; only the rows drawn are paged (`shown/2`), 20 a page, oldest first
  (`tests_page`, in the flow page's address as `pipelines_tests_page`). A
  test picked on another page is drawn above the page's rows.

  Each step's outcomes come from the run's `pipeline_steps`
  (`Pipelines.TestRun`), by pipeline: this pipeline's and, with the
  wrappers drawn, each wrapper's.
  """

  require Logger

  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxyWeb.PipelinesLive.FlowExecutions
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.PipelinesLive.FlowTestActions
  alias AlterneraProxyWeb.PipelinesLive.TestsPanel

  @per_page 20
  @page_param "pipelines_tests_page"

  @type t :: %{
          list: [PipelineTest.t()],
          saved: %{String.t() => map()},
          results: %{String.t() => map()},
          running?: boolean(),
          selected: String.t() | nil,
          generation: non_neg_integer(),
          ran_for: term(),
          masked?: boolean(),
          error: String.t() | nil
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

  @doc """
  What the list draws of `tests` at `page`: `rows`, the page's, the picked
  test first when it is on another page (`pinned`, that page), so its run
  stays shown; and `has_next?`.
  """
  @spec shown(map(), pos_integer()) :: %{
          rows: [PipelineTest.t()],
          pinned: pos_integer() | nil,
          has_next?: boolean()
        }
  def shown(%{list: list} = tests, page) do
    rows = Enum.slice(list, (page - 1) * @per_page, @per_page)
    picked = tests[:selected]
    index = Enum.find_index(list, &(&1.id == picked))

    {rows, pinned} =
      if index && not Enum.any?(rows, &(&1.id == picked)),
        do: {[Enum.at(list, index) | rows], div(index, @per_page) + 1},
        else: {rows, nil}

    %{rows: rows, pinned: pinned, has_next?: page * @per_page < length(list)}
  end

  @doc """
  The tests read for the flow's pipeline, with their latest stored
  results, when Tests is first shown; read once until `reload/2`.
  """
  @spec ensure(FlowState.t(), term()) :: FlowState.t()
  def ensure(%{tests: %{}} = state, _user), do: state
  def ensure(state, user), do: reload(state, user)

  @doc "The tests read again (a test saved or removed meanwhile), keeping what was picked."
  @spec reload(FlowState.t(), term()) :: FlowState.t()
  def reload(state, user) do
    %{pipeline: pipeline, tenant_id: tenant_id} = state
    before = Map.get(state, :tests) || %{}

    {list, error} =
      case PipelineTest.list_for_pipeline(pipeline.id, actor: user, tenant: tenant_id) do
        {:ok, tests} ->
          {Enum.sort_by(tests, &{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id}), nil}

        {:error, error} ->
          Logger.error(
            "Pipeline flow: could not read the tests of pipeline #{pipeline.id}: #{inspect(error)}"
          )

          {[], "The pipeline's tests could not be read."}
      end

    selected = before[:selected]

    %{
      state
      | tests:
          %{
            list: list,
            saved: PipelineTests.latest_results([to_string(pipeline.id)], tenant_id),
            results: Map.get(before, :results, %{}),
            running?: Map.get(before, :running?, false),
            selected: if(Enum.any?(list, &(&1.id == selected)), do: selected),
            generation: Map.get(before, :generation, 0),
            ran_for: Map.get(before, :ran_for),
            masked?: MaskingAccess.scope(user, tenant_id) != :unmasked,
            error: error
          }
          # Accept, delete, history, the stored run, the schedule, staleness.
          |> Map.merge(FlowTestActions.extras(to_string(pipeline.id), before, user, tenant_id))
    }
    |> clamp_page()
  end

  @doc """
  A run to start, when one is due: `{state, fun}` with the state marked
  running, or `{state, nil}`. Due while Tests is shown, the pipeline has
  enabled tests, and what is drawn is not what they last ran against.
  """
  @spec take_run(FlowState.t()) :: {FlowState.t(), (-> {integer(), map()}) | nil}
  def take_run(%{details_tab: :tests, tests: %{} = tests} = state) do
    enabled = Enum.filter(tests.list, & &1.enabled)
    fingerprint = fingerprint(state)

    if enabled != [] and tests.ran_for != fingerprint and not FlowState.historical?(state) do
      generation = tests.generation + 1
      tenant_id = state.tenant_id
      draft = draft_pipeline(state)

      fun = fn ->
        opts =
          case draft do
            nil ->
              []

            draft ->
              [
                pipelines:
                  TestsPanel.draft_pipelines(PipelineTests.tenant_pipelines(tenant_id), draft)
              ]
          end

        {generation, Map.new(enabled, &{&1.id, PipelineTests.run(&1, tenant_id, opts)})}
      end

      tests = %{tests | running?: true, generation: generation, ran_for: fingerprint, error: nil}
      {%{state | tests: tests}, fun}
    else
      {state, nil}
    end
  end

  def take_run(state), do: {state, nil}

  # The user's draft as a test run takes it, when the flow draws one.
  defp draft_pipeline(%{draft: %{}, drawn_from: drawn, pipeline: pipeline}),
    do: Map.put(drawn, :id, pipeline.id)

  defp draft_pipeline(_state), do: nil

  # What the tests ran against: the pipeline as drawn.
  defp fingerprint(state), do: :erlang.phash2({state.draft != nil, state.drawn_from})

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

  @doc "Runs the tests again at the next `take_run/1`."
  @spec run_again(FlowState.t()) :: FlowState.t()
  def run_again(%{tests: %{} = tests} = state), do: %{state | tests: %{tests | ran_for: nil}}
  def run_again(state), do: state

  @doc "Picks the test whose run the canvas draws (nil: none); a step's details close."
  @spec pick(FlowState.t(), String.t() | nil) :: FlowState.t()
  def pick(%{tests: %{} = tests} = state, id) do
    if is_nil(id) or Enum.any?(tests.list, &(&1.id == id)) do
      %{state | tests: %{tests | selected: id}, selected: nil}
    else
      Logger.warning("Pipeline flow: test #{inspect(id)} is not one of #{state.pipeline.id}'s")
      state
    end
  end

  def pick(state, _id), do: state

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
  The picked test's run as `FlowState.outcomes/1` draws it: the steps of
  each pipeline that ran, under its scope (`""` for this pipeline,
  `"w<n>:"` for a drawn wrapper). A pipeline the run did not reach has no
  scope, so its steps are not faded.
  """
  @spec scope_runs(FlowState.t()) :: %{String.t() => [map()]}
  def scope_runs(state) do
    case picked(state) do
      {_test, %{observed: %{pipeline_steps: by_pipeline}}} ->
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

  @doc "How many enabled tests failed in their run here (stopped matching and the like too)."
  @spec failing(FlowState.t()) :: non_neg_integer()
  def failing(%{tests: %{results: results}}),
    do: Enum.count(results, fn {_id, result} -> result.outcome not in [:passed, :disabled] end)

  def failing(_state), do: 0
end
