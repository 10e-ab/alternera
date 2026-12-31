defmodule AlterneraWeb.PipelinesLive.FlowTestActions do
  @moduledoc """
  What the flow's Tests mode does with the pipeline's tests besides
  running them (`FlowTests`), as the editor's Tests panel does
  (`TestsPanel`) on the same calls:

    * **Accept new result** of a failed run (`PipelineTests.accept_result/3`),
      **Delete** a test, a test's **History** of stored runs
      (`PipelineTests.history/2`);
    * **Run and save**: the saved pipeline's tests, stored
      (`PipelineTests.run_scope/3`);
    * **Save as test** from the preview's exchange
      (`PipelineTests.save_from_exchange/5`; of a called pipeline, a call
      test with the inputs and context the preview runs it with), or from
      an execution of the Executions tab (`save_execution/3`);
    * the pipeline's **schedule** (`TestSchedule`);
    * a test's **Check staleness** (`TestStalenessChecker`, with
      `test_staleness` licensed) and the updates it found.

  Writing (accept, delete, save, the schedule, the staleness check) needs
  the test-writing role (`TestWriteAccess`), read again for each; a run
  reads only. A stored run and a staleness check go off the host's
  process (`take/1` hands the host its jobs, `done/4` takes their
  results). What happened is the panel's notice (`tests.notice`).
  """

  require Logger

  alias Alternera.Intakes.Drafts
  alias Alternera.Licensing
  alias Alternera.Specs.Library
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestFromExchange
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.Review
  alias Alternera.Workers.TestStalenessChecker
  alias AlterneraWeb.NotificationHelpers
  alias AlterneraWeb.PipelinesLive.FlowInputs
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.FlowTestProves
  alias AlterneraWeb.PipelinesLive.FlowTests
  alias AlterneraWeb.PipelinesLive.TestSchedule
  alias AlterneraWeb.PipelinesLive.TestStatus
  alias AlterneraWeb.TestWriteAccess

  @doc """
  The extras the panel needs, read with the tests (`FlowTests.reload/2`):
  the schedule, the pending updates of `tests` (per test id) and whether
  `user` may write tests. `memberships`: the mount's, as in
  `FlowTests.reload/3`.
  """
  @spec extras(String.t(), [PipelineTest.t()], map(), term(), String.t(), [struct()] | nil) ::
          map()
  def extras(pipeline_id, tests, before, user, tenant_id, memberships \\ nil) do
    Map.merge(
      %{
        notice: nil,
        history: %{},
        schedule_form: nil,
        saving?: false,
        checking: nil,
        jobs: []
      },
      Map.take(before, [:history, :saving?, :checking, :jobs, :notice])
    )
    |> Map.merge(%{
      can_write?: TestWriteAccess.check(user, tenant_id, memberships) == :granted,
      schedule: TestSchedule.for_pipeline(pipeline_id, tenant_id, user),
      updates: PipelineTests.update_counts(Enum.map(tests, &to_string(&1.id)), tenant_id),
      # Licensed, and the tenant's pipeline test checks are on.
      staleness?:
        Licensing.feature_enabled?(:test_staleness) and
          Alternera.Settings.staleness_enabled?(tenant_id, :pipeline_tests)
    })
  end

  @doc "Makes a failed run's result the test's expectations, and runs the tests again."
  @spec accept(FlowState.t(), String.t(), term()) :: FlowState.t()
  def accept(state, id, user) do
    with :granted <- access(state, user, "accept", "change tests"),
         %PipelineTest{} = test <- own(state, id),
         %{} = result <- state.tests.results[test.id] do
      case PipelineTests.accept_result(test, result, actor: user, tenant: state.tenant_id) do
        {:ok, _updated} ->
          state
          |> FlowTests.reload(user)
          |> FlowTests.run_again()
          |> notice(:info, "Accepted the new result of #{test.name}.")

        {:error, error} ->
          # Logged by `accept_result/3`.
          notice(state, :error, "The new result could not be accepted: #{format(error)}")
      end
    else
      {:refused, message} -> notice(state, :error, message)
      nil -> notice(state, :error, "Run the test first: there is no result to accept.")
    end
  end

  @doc """
  **Accept** on one failed expectation of a test's run here, outside
  the editor: that row takes what the run observed
  (`Review.accept_pipeline_failures/4`), the test's other rows stay, and
  the test is saved at once and run again. `failure_id` is the failed
  row's id (a `TestRun` result's `detail.failed` entry).
  """
  @spec fix_accept(FlowState.t(), String.t(), String.t(), term()) :: FlowState.t()
  def fix_accept(state, test_id, failure_id, user) do
    with :granted <- access(state, user, "update value", "change tests"),
         {%PipelineTest{} = test, result, _failure} <- failure(state, test_id, failure_id) do
      case Review.accept_pipeline_failures(test, [failure_id], result,
             actor: user,
             tenant: state.tenant_id
           ) do
        {:ok, _updated} ->
          state
          |> FlowTests.reload(user)
          |> FlowTests.run_again()
          |> notice(:info, "Updated the expected value in #{test.name}.")

        {:error, error} ->
          Logger.warning(
            "Pipeline flow: could not update #{failure_id} of test #{test.id}: #{inspect(error)}"
          )

          state
          |> FlowTests.reload(user)
          |> notice(:error, "The value could not be updated: #{fix_error(error)}")
      end
    else
      {:refused, message} -> notice(state, :error, message)
      nil -> notice(state, :error, "Run the test again: that failure is not in its last run.")
    end
  end

  @doc """
  **Ignore** a header or a JSON body path of one failed expectation, as a
  rule of the test (`Review.ignore_pipeline_field/4`), saved at once; the
  test runs again. `kind` is `"header"` or `"body"` and `name` the header or
  the path: one of the options `PipelineTests.ignorable/2` gives the failure.
  """
  @spec fix_ignore(FlowState.t(), String.t(), String.t(), String.t(), String.t(), term()) ::
          FlowState.t()
  def fix_ignore(state, test_id, failure_id, kind, name, user) do
    with :granted <- access(state, user, "ignore field", "change tests"),
         {%PipelineTest{} = test, _result, failure} <- failure(state, test_id, failure_id),
         {_kind, _type, _name} = field <- ignorable(test, failure, kind, name) do
      case Review.ignore_pipeline_field(test, field, :test,
             actor: user,
             tenant: state.tenant_id
           ) do
        {:ok, _updated} ->
          state
          |> FlowTests.reload(user)
          |> FlowTests.run_again()
          |> notice(:info, "#{test.name} ignores #{ignored_text(field)} from now on.")

        {:error, error} ->
          Logger.warning(
            "Pipeline flow: could not ignore #{inspect(field)} in test #{test.id}: " <>
              inspect(error)
          )

          state
          |> FlowTests.reload(user)
          |> notice(:error, "The ignore rule could not be saved: #{fix_error(error)}")
      end
    else
      {:refused, message} ->
        notice(state, :error, message)

      nil ->
        notice(state, :error, "Run the test again: that failure is not in its last run.")

      :not_offered ->
        Logger.warning(
          "Pipeline flow: #{kind} #{inspect(name)} is not ignorable in #{failure_id} of #{test_id}"
        )

        notice(state, :error, "That field cannot be ignored here.")
    end
  end

  @doc """
  The ignore options of a failure as the fix buttons offer them:
  `[{"header" | "body", name}]` (`PipelineTests.ignorable/2`).
  """
  @spec ignore_options(PipelineTest.t(), map()) :: [{String.t(), String.t()}]
  def ignore_options(%PipelineTest{} = test, failure) do
    for {kind, _type, name} <- PipelineTests.ignorable(test, failure),
        do: {to_string(kind), name}
  end

  def ignore_options(_test, _failure), do: []

  # The test, its run here and the failed row `failure_id` of it, or nil.
  defp failure(%{tests: %{} = tests} = state, test_id, failure_id) do
    with %PipelineTest{} = test <- own(state, test_id),
         %{detail: %{} = detail} = result <- tests.results[test.id],
         %{} = failure <-
           Enum.find(List.wrap(detail[:failed]), &(to_string(&1[:id]) == failure_id)) do
      {test, result, failure}
    else
      {:refused, _message} = refused -> refused
      _none -> nil
    end
  end

  defp failure(_state, _test_id, _failure_id), do: nil

  defp ignorable(test, failure, kind, name) do
    Enum.find(PipelineTests.ignorable(test, failure), :not_offered, fn {offered, _type, value} ->
      to_string(offered) == kind and value == name
    end)
  end

  defp ignored_text({:header, _type, name}), do: "header #{name}"
  defp ignored_text({:body, _type, path}), do: path

  defp fix_error(stale) when is_tuple(stale) and elem(stale, 0) == :stale,
    do: "the test changed meanwhile; it was read again"

  defp fix_error(:pipeline_changed), do: "the pipeline was saved since this run; run it again"
  defp fix_error(:nothing_observed), do: "the run observed nothing to take"
  defp fix_error(error), do: format(error)

  @doc """
  Says that a test proves `scenario_id`, a scenario of a spec that links to
  the pipeline (`FlowTestProves`).
  """
  @spec prove(FlowState.t(), String.t(), String.t(), term()) :: FlowState.t()
  def prove(state, id, scenario_id, user) do
    with :granted <- access(state, user, "prove", "link tests to scenarios"),
         %PipelineTest{request_draft_id: nil} = test <- own(state, id),
         {:ok, _link} <- Library.link_test(state.tenant_id, user, scenario_id, test.id) do
      state |> FlowTestProves.reread(user) |> notice(:info, "#{test.name} proves the scenario.")
    else
      {:refused, message} ->
        notice(state, :error, message)

      # Logged by the Library.
      {:error, error} ->
        state
        |> FlowTestProves.reread(user)
        |> notice(:error, "The scenario was not added: #{Library.error_message(error)}")

      _gone ->
        Logger.warning("Pipeline flow: no test #{inspect(id)} here to link to a scenario")
        notice(state, :error, "That test is not there any more.")
    end
  end

  @doc "Deletes a test."
  @spec delete(FlowState.t(), String.t(), term()) :: FlowState.t()
  def delete(state, id, user) do
    with :granted <- access(state, user, "delete", "change tests"),
         %PipelineTest{} = test <- own(state, id) do
      case destroy(test, user, state.tenant_id) do
        :ok ->
          state |> FlowTests.reload(user) |> notice(:info, "Deleted test #{test.name}.")

        {:error, error} ->
          Logger.error(
            "Pipeline flow: could not delete pipeline test #{test.id}: #{inspect(error)}"
          )

          notice(state, :error, "The test could not be deleted: #{format(error)}")
      end
    else
      {:refused, message} -> notice(state, :error, message)
      nil -> notice(state, :error, "That test is no longer there.")
    end
  end

  @doc "Opens or closes a test's history of stored runs (read when it opens)."
  @spec toggle_history(FlowState.t(), String.t()) :: FlowState.t()
  def toggle_history(%{tests: tests} = state, id) do
    case find(state, id) do
      nil ->
        notice(state, :error, "That test is no longer there.")

      test ->
        history =
          if Map.has_key?(tests.history, test.id),
            do: Map.delete(tests.history, test.id),
            else: Map.put(tests.history, test.id, PipelineTests.history(test, state.tenant_id))

        %{state | tests: %{tests | history: history}}
    end
  end

  @doc "Asks for a stored run of the saved pipeline's tests; the host starts it (`take/1`)."
  @spec run_saved(FlowState.t()) :: FlowState.t()
  def run_saved(%{tests: %{saving?: false} = tests} = state),
    do: %{state | tests: %{tests | saving?: true, jobs: [:run_saved | tests.jobs]}}

  def run_saved(state), do: state

  @doc """
  The tests run and stored after the pipeline was saved, notifying of what
  fails (`PipelineTests.run_after_save/3`). What ran here before was against
  the old pipeline, so it goes.
  """
  @spec run_after_save(FlowState.t()) :: FlowState.t()
  def run_after_save(%{tests: %{} = tests} = state) do
    %{
      state
      | tests: %{
          tests
          | results: %{},
            saving?: true,
            jobs: [:run_after_save | List.delete(tests.jobs, :run_saved)]
        }
    }
  end

  @doc "Saves a test of the pipeline from the preview's exchange, and lists it."
  @spec save_from_preview(FlowState.t(), term()) :: FlowState.t()
  def save_from_preview(state, user) do
    with :granted <- access(state, user, "save", "create tests"),
         id when is_binary(id) <- preview_exchange(state) do
      pipeline_id = to_string(state.pipeline.id)

      case PipelineTests.save_from_exchange(id, pipeline_id, user, state.tenant_id,
             call: call_values(state, user),
             request_draft: FlowRequestDraft.row(state)
           ) do
        {:ok, test} ->
          state
          |> FlowTests.reload(user)
          |> FlowTests.show_test(test.id)
          |> saved_notice(test)

        {:error, message} ->
          Logger.warning(
            "Pipeline flow: could not save a test of #{pipeline_id} from exchange #{id}: #{message}"
          )

          notice(state, :error, message)
      end
    else
      {:refused, message} -> notice(state, :error, message)
      nil -> notice(state, :error, "There is no stored exchange to make a test from.")
    end
  end

  @doc """
  **Save as test** on an execution of the Executions tab: a test of the
  pipeline from that execution's exchange. Saved, the flow goes to Tests
  with the new test picked and the panel's notice saying so; refused, the
  flow stays and the notice is the flow's (`edit_notice`). A called
  pipeline's test takes the preview's call inputs only while the preview
  runs on that exchange (picking an execution previews it).
  """
  @spec save_execution(FlowState.t(), String.t(), term()) :: FlowState.t()
  def save_execution(state, exchange_id, user) do
    pipeline_id = to_string(state.pipeline.id)

    with :granted <- access(state, user, "save execution", "create tests"),
         call = if(preview_exchange(state) == exchange_id, do: call_values(state, user)),
         {:ok, test} <-
           PipelineTests.save_from_exchange(exchange_id, pipeline_id, user, state.tenant_id,
             call: call,
             request_draft: FlowRequestDraft.row(state)
           ) do
      state
      |> FlowState.show_details_tab("tests", user)
      |> FlowTests.show_test(test.id)
      |> FlowTests.pick(test.id)
      |> saved_notice(test)
    else
      {:refused, message} ->
        %{state | edit_notice: {:error, message}}

      {:error, message} ->
        Logger.warning(
          "Pipeline flow: could not save a test of #{pipeline_id} from execution exchange " <>
            "#{exchange_id}: #{message}"
        )

        %{state | edit_notice: {:error, message}}
    end
  end

  # The inputs and context the preview runs the pipeline's call with, when
  # it runs as one: a test saved of a called pipeline takes them over the
  # recorded call's (`PipelineTests.save_from_exchange/5`).
  defp call_values(%{preview: %{setup: %{}, edit: %{}}} = state, user) do
    {values, _sample} = FlowInputs.run_values(state, state.pipeline, user)

    case Map.get(values, :call) do
      %{} = inputs -> %{inputs: inputs, context: Map.get(values, :context)}
      _not_a_call -> nil
    end
  end

  defp call_values(_state, _user), do: nil

  @doc "The exchange the preview runs on, when it is stored (not a linked exchange's copy)."
  @spec preview_exchange(FlowState.t()) :: String.t() | nil
  def preview_exchange(%{preview: %{exchange_id: id, setup: %{copy_at: nil}}}) when is_binary(id),
    do: id

  def preview_exchange(_state), do: nil

  defp staleness_refusal(tenant_id) do
    if Alternera.Settings.staleness_enabled?(tenant_id, :pipeline_tests),
      do: "Staleness checks need licensing.",
      else: "Staleness checks for pipeline tests are off in this tenant's settings."
  end

  @doc "Asks for a test's staleness check; the host starts it (`take/1`)."
  @spec check_staleness(FlowState.t(), String.t(), term()) :: FlowState.t()
  def check_staleness(%{tests: tests} = state, id, user) do
    # The switch is read now, not only from `tests.staleness?`: the flow may
    # have loaded before the tenant turned pipeline test checks off.
    with true <-
           (tests.staleness? and
              Alternera.Settings.staleness_enabled?(state.tenant_id, :pipeline_tests)) ||
             {:refused, staleness_refusal(state.tenant_id)},
         true <- is_nil(tests.checking) || {:refused, "A staleness check is running."},
         :granted <- access(state, user, "check_staleness", "check tests for staleness"),
         %PipelineTest{} = test <- find(state, id) do
      %{state | tests: %{tests | checking: test.id, jobs: [{:staleness, test.id} | tests.jobs]}}
    else
      {:refused, message} -> notice(state, :error, message)
      nil -> notice(state, :error, "That test is no longer there.")
    end
  end

  # ── the schedule ─────────────────────────────────────────────────────

  @doc "The schedule's form, opened (`:edit`), changed, toggled or closed; saved; removed."
  @spec schedule(FlowState.t(), atom(), map(), term()) :: FlowState.t()
  def schedule(%{tests: tests} = state, :edit, _params, user) do
    case access(state, user, "schedule_edit", "change test schedules") do
      :granted ->
        %{state | tests: %{tests | schedule_form: TestSchedule.new_form(tests.schedule)}}

      {:refused, message} ->
        notice(state, :error, message)
    end
  end

  def schedule(%{tests: %{schedule_form: form} = tests} = state, :change, params, _user)
      when not is_nil(form),
      do: %{state | tests: %{tests | schedule_form: TestSchedule.validate(params)}}

  def schedule(%{tests: %{schedule_form: form} = tests} = state, :toggle, _params, _user)
      when not is_nil(form),
      do: %{state | tests: %{tests | schedule_form: TestSchedule.toggle_enabled(form)}}

  def schedule(%{tests: tests} = state, :cancel, _params, _user),
    do: %{state | tests: %{tests | schedule_form: nil}}

  def schedule(%{tests: tests} = state, :save, params, user) do
    case access(state, user, "schedule_save", "change test schedules") do
      :granted ->
        target = {:pipeline, to_string(state.pipeline.id)}

        case TestSchedule.save(tests.schedule, target, params, user, state.tenant_id) do
          {:ok, schedule} ->
            %{state | tests: %{tests | schedule: schedule, schedule_form: nil}}
            |> notice(:info, "Saved the test schedule.")

          # Logged by `TestSchedule.save/5`.
          {:error, form} ->
            %{state | tests: %{tests | schedule_form: form}}
        end

      {:refused, message} ->
        notice(state, :error, message)
    end
  end

  def schedule(%{tests: %{schedule: %{} = schedule} = tests} = state, :remove, _params, user) do
    case access(state, user, "schedule_remove", "change test schedules") do
      :granted ->
        case TestSchedule.remove(schedule, user, state.tenant_id) do
          :ok ->
            %{state | tests: %{tests | schedule: nil, schedule_form: nil}}
            |> notice(:info, "Removed the test schedule.")

          # Logged by `TestSchedule.remove/3`.
          {:error, error} ->
            notice(state, :error, "The schedule could not be removed: #{format(error)}")
        end

      {:refused, message} ->
        notice(state, :error, message)
    end
  end

  def schedule(state, what, _params, _user) do
    Logger.warning("Pipeline flow: ignored a schedule #{what} with no form or schedule")
    state
  end

  # ── jobs off the host's process ─────────────────────────────────────

  @doc """
  The jobs asked for, for the host's `start_async/3`: `{state, [{name,
  fun}]}`, `name` `:flow_tests_saved` or `:flow_tests_staleness`.
  """
  @spec take(FlowState.t(), term()) :: {FlowState.t(), [{atom(), (-> term())}]}
  def take(%{tests: %{jobs: [_ | _] = jobs} = tests} = state, user) do
    tenant_id = state.tenant_id
    pipeline_id = to_string(state.pipeline.id)
    draft = FlowRequestDraft.row(state)
    scope = if draft, do: {:request_draft, draft}, else: {:pipeline, pipeline_id}

    started =
      Enum.map(Enum.reverse(jobs), fn
        :run_saved ->
          {:flow_tests_saved,
           fn ->
             PipelineTests.run_scope(scope, tenant_id, trigger: :manual, actor: user)
           end}

        # A draft's failures are for whoever works on the request: nobody is
        # notified, and nothing of it is live.
        :run_after_save when draft != nil ->
          {:flow_tests_saved,
           fn ->
             PipelineTests.run_scope(scope, tenant_id, trigger: :manual, actor: user)
           end}

        :run_after_save ->
          {:flow_tests_saved,
           fn ->
             PipelineTests.run_after_save(pipeline_id, tenant_id, actor: user)
           end}

        {:staleness, id} ->
          {:flow_tests_staleness,
           fn -> {id, TestStalenessChecker.check_pipeline_test(id, tenant_id)} end}
      end)

    {%{state | tests: %{tests | jobs: []}}, started}
  end

  def take(state, _user), do: {state, []}

  @doc "A job's result, from the host's `handle_async/3`."
  @spec done(FlowState.t(), atom(), term(), term()) :: FlowState.t()
  def done(%{tests: %{}} = state, :flow_tests_saved, result, user) do
    state = put_in(state.tests.saving?, false)

    case result do
      {:ok, {:ok, _run, []}} ->
        notice(state, :info, "No enabled tests to run.")

      {:ok, {:ok, _run, results}} ->
        state
        |> FlowTests.reload(user)
        |> reload_open_histories()
        |> notice(:info, "Ran and stored the tests: #{TestStatus.summary(results)}.")

      {:ok, {:error, error}} ->
        Logger.error(
          "Pipeline flow: the stored run of #{state.pipeline.id} failed: #{inspect(error)}"
        )

        notice(state, :error, "The tests could not run.")

      {:exit, reason} ->
        Logger.error(
          "Pipeline flow: the stored run of #{state.pipeline.id} exited: #{inspect(reason)}"
        )

        notice(state, :error, "The tests could not run.")
    end
  end

  def done(%{tests: %{}} = state, :flow_tests_staleness, result, user) do
    state = put_in(state.tests.checking, nil)

    case result do
      {:ok, {_id, %{disabled: true}}} ->
        notice(
          state,
          :info,
          "Staleness checks for pipeline tests are off in this tenant's settings."
        )

      {:ok, {_id, %{candidates_created: created}}} when is_integer(created) ->
        state
        |> FlowTests.reload(user)
        |> notice(:info, staleness_text(created))

      {:ok, {id, other}} ->
        Logger.warning("Pipeline flow: the staleness check of #{id} answered #{inspect(other)}")
        notice(state, :error, "The staleness check found nothing to compare.")

      {:exit, reason} ->
        Logger.error("Pipeline flow: a staleness check exited: #{inspect(reason)}")
        notice(state, :error, "The staleness check failed.")
    end
  end

  def done(state, _name, _result, _user), do: state

  # ── helpers ─────────────────────────────────────────────────────────

  @doc "Clears the panel's notice."
  @spec dismiss(FlowState.t()) :: FlowState.t()
  def dismiss(%{tests: %{} = tests} = state), do: %{state | tests: %{tests | notice: nil}}
  def dismiss(state), do: state

  @doc "What happened, as the panel's notice."
  @spec tell(FlowState.t(), :info | :error, String.t()) :: FlowState.t()
  def tell(state, kind, text), do: notice(state, kind, text)

  # A test whose bodies the recording kept only in part is saved with a
  # warning that says so (`PipelineTestFromExchange.cut_note/1`).
  defp saved_notice(state, test) do
    case PipelineTestFromExchange.cut_note(test) do
      nil -> notice(state, :info, "Saved test #{test.name}.")
      note -> notice(state, :warning, "Saved test #{test.name}. " <> note)
    end
  end

  defp notice(%{tests: %{} = tests} = state, kind, text),
    do: %{state | tests: %{tests | notice: {kind, text}}}

  # Tests could not be shown (an earlier revision, a new pipeline): the
  # flow's own notice says it.
  defp notice(state, kind, text), do: %{state | edit_notice: {kind, text}}

  defp reload_open_histories(%{tests: tests} = state) do
    history =
      Map.new(tests.history, fn {id, _rows} ->
        case Enum.find(tests.list, &(&1.id == id)) do
          nil -> {id, []}
          test -> {id, PipelineTests.history(test, state.tenant_id)}
        end
      end)

    %{state | tests: %{tests | history: history}}
  end

  defp find(%{tests: %{list: list}}, id),
    do: Enum.find(list, &(to_string(&1.id) == to_string(id)))

  defp find(_state, _id), do: nil

  defp destroy(test, user, tenant_id) do
    case PipelineTest.destroy(test, actor: user, tenant: tenant_id) do
      :ok -> :ok
      {:ok, _destroyed} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  # The test, when `state` may change it: on a request's draft only one it holds.
  defp own(state, id) do
    with %PipelineTest{} = test <- find(state, id) do
      if FlowTests.own?(state, test),
        do: test,
        else: {:refused, "This is the pipeline's test: change it on the pipeline, not here."}
    end
  end

  defp access(state, user, event, action) do
    draft = FlowRequestDraft.row(state)

    case TestWriteAccess.check(user, state.tenant_id) do
      :granted ->
        # Read now: the request may have been closed since the flow was.
        if draft == nil or Drafts.open?(draft) do
          :granted
        else
          Logger.warning("Pipeline flow tests #{event}: refused, the draft's request is closed")
          {:refused, "The request is closed, so its tests cannot be changed."}
        end

      access ->
        TestWriteAccess.log_refusal("Pipeline flow tests #{event}", user, state.tenant_id, access)
        {:refused, TestWriteAccess.refusal_message(access, action)}
    end
  end

  defp format(error), do: NotificationHelpers.format_ash_error(error)

  defp staleness_text(0), do: "No newer traffic answers differently."
  defp staleness_text(1), do: "1 update found: newer traffic answers differently."
  defp staleness_text(n), do: "#{n} updates found: newer traffic answers differently."
end
