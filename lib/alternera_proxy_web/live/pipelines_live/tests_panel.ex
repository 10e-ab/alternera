defmodule AlterneraProxyWeb.PipelinesLive.TestsPanel do
  @moduledoc """
  The pipeline editor's **Tests** panel (spec 067 P1, FR-031): the tests
  of the pipeline being edited (`Testing.PipelineTest`), each with its
  name, the method and path of its input and the result of its last run
  in this editor.

  **Run all** and a test's **Run** run against the DRAFT: the tenant's
  pipelines in stored form (`PipelineTests.tenant_pipelines/1`) with the
  edited pipeline's entry replaced by the editor's current state
  (`draft_pipelines/1`, `Editor.Save.preview_pipeline/2` plus the priority and
  the enabled switch). A run goes off the LiveView process
  (`start_async(:tests, …)`); each carries the generation it started
  under, and a result from an older one is dropped, as the preview's
  background run does. Draft results live in the editor's assigns only,
  never stored (FR-037).

  A result shows as a pill, sky for a pass and orange for a failure (the
  pair `ObservatoryLive.StatusColours` uses, safe for red-green colour
  blindness), always with the outcome in words. A failure lists each
  failing expectation (type, expected, actual, reason); stopped matching,
  answered by another, disabled and an error say what happened.
  **Accept new result** on a failed test makes that run's result the
  expectations (`PipelineTests.accept_result/3`) and runs the test again.
  A test whose input holds a `[REDACTED]` header a step reads carries a
  warning naming the headers (`redaction_flags`, FR-015).

  Beside each draft result the panel shows the test's latest STORED
  result (`PipelineTests.latest_results/2`, FR-040), and a summary line
  ("Saved: 3 passing · Draft: 1 failing"). **Run and save** runs the
  SAVED pipeline's tests (`PipelineTests.run_scope({:pipeline, id}, …)`)
  off the LiveView process (`start_async(:tests_saved_run, …)`) and
  stores the run (FR-038); the draft is left out of it. A test's
  **History** lists its last stored results (`PipelineTests.history/3`,
  FR-041): when, the outcome, and the version of the pipeline it ran
  against. With `version_history` licensed a row also names who saved
  that version and opens it in the editor's History panel
  (`tests_show_version`, which hands the version to
  `Components.VersionHistory` as `focus_version`).

  **Auto-test** (FR-032), a switch in the panel's heading, per editor
  session and off at first: while it is on, every change to the draft
  (`draft_changed/1`, which the editor calls at its change points) runs
  all the enabled tests against the draft
  `:pipeline_autotest_debounce_ms` (500) after the last change, through
  `send_update_after/3` and a token: a newer change supersedes a run
  still waiting, and a run in flight is superseded by the generation
  counter, never queued. Turning it on runs the tests at once. Its
  results are draft results, never stored (FR-037). While it is on, the
  Tests toggle in the editor's heading carries a badge: the passing count,
  the failing count, or running.

  **Review failures** (spec 067 S5), in the heading while a test's latest
  stored run failed and only for a member who may write tests, asks the
  Pipelines page (`{:pipeline_test_review, {:pipeline, id}}`) to open
  `PipelinesLive.TestReview` on this pipeline's failing tests.

  Staleness on stubs (spec 067 S7, FR-042 to FR-045): a test's **Check
  staleness** (with `test_staleness` licensed, for a member who may write
  tests) checks its stubs against newer recorded traffic
  (`TestStalenessChecker.check_pipeline_test/2`, off the LiveView process
  with `start_async(:tests_staleness, …)`) and says how many updates the
  test has. A test with pending updates carries an **Update** pill
  (`PipelineTests.update_counts/2`), and the heading a **Review updates**
  button that asks the page (`{:pipeline_test_review_updates, {:pipeline,
  id}}`) to open `TestReview`'s update mode. The page calls
  `reload_updates/1` (through the editor) when a check or a verdict
  anywhere changes them.

  With the Workbench on, for a member who may write tests, a test's pencil
  opens it in the pipeline test editor (`Workbench.PipelineTestEditorItem`,
  `"pipeline-test:<id>"`) and **New test** in the heading opens a new test
  of this pipeline there (`"pipeline-test:new?pipeline=<id>"`); New test
  is left out for a member who sees recorded values masked. Both are
  `data-workbench-open` buttons the Workbench's hook catches.

  The editor delegates `events/0` here (`handle_event/3`) and the
  `:tests` async result (`handle_async/3`). The panel's events are let
  through in a read-only editor: running reads only, and saving, accepting
  and deleting a test need the test-writing role (`TestWriteAccess`),
  not the pipeline-writing one, and check it themselves. The editor's
  preview offers **Save as pipeline test** (`save_pipeline_test`) on its
  exchange, owned by the pipeline being edited.
  """

  use Phoenix.Component

  require Logger

  import Phoenix.LiveView, only: [start_async: 3, send_update_after: 3]
  import AlterneraProxyWeb.AlterneraCoreComponents, only: [alternera_detail_list: 1]
  import AlterneraProxyWeb.Components.Callout, only: [callout: 1]
  import AlterneraProxyWeb.Components.Disclosure, only: [disclosure_chevron: 1]
  import AlterneraProxyWeb.Components.EnabledSwitch, only: [switch_button: 1]
  import AlterneraProxyWeb.Components.HelpLink, only: [help_link: 1]
  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]

  require Ash.Query

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.MaskToken
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTestApi
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxy.Workers.TestStalenessChecker
  alias AlterneraProxyWeb.Components.BeforeAfterComponents
  alias AlterneraProxyWeb.Components.SavePipelineTest
  alias AlterneraProxyWeb.NotificationHelpers
  alias AlterneraProxyWeb.ObservatoryLive.StatusColours
  alias AlterneraProxyWeb.PipelinesLive.Editor.Save
  alias AlterneraProxyWeb.PipelinesLive.TestSchedule
  alias AlterneraProxyWeb.PipelinesLive.TestStatus
  alias AlterneraProxyWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraProxyWeb.TestWriteAccess
  alias Phoenix.LiveView.JS

  @events ~w(toggle_tests tests_run_all tests_run tests_accept tests_delete save_pipeline_test
    tests_run_saved tests_toggle_history tests_show_version tests_toggle_auto
    tests_schedule_edit tests_schedule_change tests_schedule_save tests_schedule_toggle
    tests_schedule_cancel tests_schedule_remove tests_review tests_check_staleness
    tests_review_updates)

  @doc "The editor events this panel handles."
  def events, do: @events

  @doc "The panel's assigns at rest, set once per editor session."
  def init(socket) do
    socket
    |> assign_new(:show_tests, fn -> false end)
    |> assign_new(:tests_list, fn -> nil end)
    |> assign_new(:tests_results, fn -> %{} end)
    |> assign_new(:tests_running, fn -> nil end)
    |> assign_new(:tests_generation, fn -> 0 end)
    |> assign_new(:tests_auto, fn -> false end)
    |> assign_new(:tests_auto_token, fn -> 0 end)
    |> assign_new(:tests_auto_pending, fn -> false end)
    |> assign_new(:tests_saved, fn -> %{} end)
    |> assign_new(:tests_saving, fn -> false end)
    |> assign_new(:tests_history_open, fn -> MapSet.new() end)
    |> assign_new(:tests_history, fn -> %{} end)
    |> assign_new(:tests_versions, fn -> %{} end)
    |> assign_new(:history_focus_version, fn -> nil end)
    |> assign_new(:tests_schedule, fn -> nil end)
    |> assign_new(:tests_schedule_loaded, fn -> false end)
    |> assign_new(:tests_schedule_form, fn -> nil end)
    |> assign_new(:tests_updates, fn -> %{} end)
    |> assign_new(:tests_staleness_checking, fn -> nil end)
    |> assign_new(:can_create_test, fn %{current_user: user, tenant_id: tenant_id} ->
      TestWriteAccess.granted?(TestWriteAccess.check(user, tenant_id))
    end)
    # A failing expectation's values are recorded traffic: a viewer who sees
    # recorded values masked (`MaskingAccess`) sees which expectation failed,
    # not the values.
    |> assign_new(:tests_values_masked, fn %{current_user: user, tenant_id: tenant_id} ->
      MaskingAccess.scope(user, tenant_id) != :unmasked
    end)
  end

  # ── events ─────────────────────────────────────────────────────────────

  @doc "One of `events/0`; returns `{:noreply, socket}`."
  def handle_event("toggle_tests", _params, socket) do
    socket = assign(socket, :show_tests, !socket.assigns.show_tests)

    {:noreply,
     if(socket.assigns.show_tests, do: socket |> load() |> load_schedule(), else: socket)}
  end

  def handle_event("tests_run_all", _params, socket), do: {:noreply, run_all(socket, :manual)}

  # Auto-test on runs the tests at once, so the badge never shows a
  # result from before the switch; off drops a run still waiting.
  def handle_event("tests_toggle_auto", _params, socket) do
    if socket.assigns.tests_auto do
      {:noreply, assign(socket, tests_auto: false, tests_auto_pending: false)}
    else
      {:noreply, socket |> assign(:tests_auto, true) |> run_all(:auto)}
    end
  end

  def handle_event("tests_run", %{"id" => id}, socket) do
    case find(socket, id) do
      nil -> {:noreply, missing(socket, "tests_run", id)}
      test -> {:noreply, run(socket, [test], test.id)}
    end
  end

  # The SAVED pipeline's tests, stored (FR-038): what the Pipelines page
  # runs, for this pipeline. Reads only, as a draft run does, so a
  # read-only editor offers it too.
  def handle_event("tests_run_saved", _params, socket) do
    %{current_user: user, tenant_id: tenant_id, pipeline: pipeline} = socket.assigns

    cond do
      socket.assigns.tests_saving ->
        {:noreply, socket}

      is_nil(pipeline.id) ->
        Logger.warning("PipelinesLive.TestsPanel: tests_run_saved on an unsaved pipeline")
        {:noreply, socket}

      true ->
        {:noreply,
         socket
         |> assign(:tests_saving, true)
         |> start_async(:tests_saved_run, fn ->
           PipelineTests.run_scope({:pipeline, pipeline.id}, tenant_id,
             trigger: :manual,
             actor: user
           )
         end)}
    end
  end

  # Review failures (spec 067 S5): the failure review of this pipeline's
  # tests whose latest stored run failed, opened by the Pipelines page
  # (`TestReview`), which hosts the editor. Needs the test-writing role.
  def handle_event("tests_review", _params, socket) do
    case {access(socket, "tests_review", "review test failures"), socket.assigns.pipeline.id} do
      {:granted, nil} ->
        Logger.warning("PipelinesLive.TestsPanel: tests_review on an unsaved pipeline")
        {:noreply, socket}

      {:granted, id} ->
        send(self(), {:pipeline_test_review, {:pipeline, id}})
        {:noreply, socket}

      {{:refused, message}, _id} ->
        {:noreply, NotificationHelpers.notify_error(socket, message)}
    end
  end

  # Review updates (spec 067 S7): the update review of this pipeline's
  # tests, opened by the Pipelines page (`TestReview`). Needs the
  # test-writing role.
  def handle_event("tests_review_updates", _params, socket) do
    case {access(socket, "tests_review_updates", "review test updates"),
          socket.assigns.pipeline.id} do
      {:granted, nil} ->
        Logger.warning("PipelinesLive.TestsPanel: tests_review_updates on an unsaved pipeline")
        {:noreply, socket}

      {:granted, id} ->
        send(self(), {:pipeline_test_review_updates, {:pipeline, id}})
        {:noreply, socket}

      {{:refused, message}, _id} ->
        {:noreply, NotificationHelpers.notify_error(socket, message)}
    end
  end

  # Check staleness (spec 067 S7): the test's stubs against newer recorded
  # traffic, one check at a time.
  def handle_event("tests_check_staleness", %{"id" => id}, socket) do
    tenant_id = socket.assigns.tenant_id

    cond do
      not AlterneraProxy.Licensing.feature_enabled?(:test_staleness) ->
        Logger.warning("PipelinesLive.TestsPanel: tests_check_staleness without test_staleness")
        {:noreply, NotificationHelpers.notify_error(socket, "Staleness checks need licensing")}

      not AlterneraProxy.Settings.staleness_enabled?(tenant_id, :pipeline_tests) ->
        Logger.warning("PipelinesLive.TestsPanel: tests_check_staleness while checks are off")

        {:noreply,
         NotificationHelpers.notify_error(
           socket,
           "Staleness checks for pipeline tests are off in this tenant's settings"
         )}

      socket.assigns.tests_staleness_checking ->
        {:noreply, NotificationHelpers.notify_info(socket, "A staleness check is running")}

      true ->
        with :granted <- access(socket, "tests_check_staleness", "check tests for staleness"),
             %{} = test <- find(socket, id) || missing_test(socket, id) do
          {:noreply,
           socket
           |> assign(:tests_staleness_checking, test.id)
           |> start_async(:tests_staleness, fn ->
             {test.id, TestStalenessChecker.check_pipeline_test(test.id, tenant_id)}
           end)}
        else
          {:refused, message} -> {:noreply, NotificationHelpers.notify_error(socket, message)}
          {:missing, socket} -> {:noreply, socket}
        end
    end
  end

  def handle_event("tests_toggle_history", %{"id" => id}, socket) do
    case find(socket, id) do
      nil ->
        {:noreply, missing(socket, "tests_toggle_history", id)}

      test ->
        open = socket.assigns.tests_history_open

        if MapSet.member?(open, test.id) do
          {:noreply, assign(socket, :tests_history_open, MapSet.delete(open, test.id))}
        else
          {:noreply,
           socket
           |> assign(:tests_history_open, MapSet.put(open, test.id))
           |> load_history(test)}
        end
    end
  end

  # A history row's version, opened in the editor's History panel
  # (`version_history` only, as the panel is).
  def handle_event("tests_show_version", %{"version" => version_id}, socket) do
    if AlterneraProxy.Licensing.feature_enabled?(:version_history) do
      {:noreply, assign(socket, show_history: true, history_focus_version: version_id)}
    else
      Logger.warning("PipelinesLive.TestsPanel: tests_show_version without version_history")
      {:noreply, socket}
    end
  end

  def handle_event("tests_accept", %{"id" => id}, socket) do
    with :granted <- access(socket, "tests_accept"),
         %PipelineTest{} = test <- find(socket, id),
         {:ok, result} <- run_result(socket, test) do
      %{current_user: user, tenant_id: tenant_id} = socket.assigns

      case PipelineTests.accept_result(test, result, actor: user, tenant: tenant_id) do
        {:ok, _updated} ->
          socket =
            socket
            |> assign(:tests_list, nil)
            |> load()
            |> NotificationHelpers.notify_success("Accepted the new result of #{test.name}")

          {:noreply, run(socket, List.wrap(find(socket, id)), test.id)}

        {:error, error} ->
          # Logged by `accept_result/3`.
          {:noreply,
           NotificationHelpers.notify_error(
             socket,
             "The new result could not be accepted: #{NotificationHelpers.format_ash_error(error)}"
           )}
      end
    else
      {:refused, message} ->
        {:noreply, NotificationHelpers.notify_error(socket, message)}

      :not_run ->
        Logger.warning("PipelinesLive.TestsPanel ignored tests_accept: #{id} has no run result")

        {:noreply,
         NotificationHelpers.notify_error(
           socket,
           "Run the test first: it has no result to accept"
         )}

      nil ->
        {:noreply, missing(socket, "tests_accept", id)}
    end
  end

  def handle_event("tests_delete", %{"id" => id}, socket) do
    with :granted <- access(socket, "tests_delete"),
         %PipelineTest{} = test <- find(socket, id) do
      %{current_user: user, tenant_id: tenant_id} = socket.assigns

      case destroy(test, user, tenant_id) do
        :ok ->
          {:noreply,
           socket
           |> assign(:tests_list, Enum.reject(socket.assigns.tests_list, &(&1.id == test.id)))
           |> assign(:tests_results, Map.delete(socket.assigns.tests_results, test.id))
           |> NotificationHelpers.notify_success("Deleted test #{test.name}")}

        {:error, error} ->
          Logger.error(
            "PipelinesLive.TestsPanel: could not delete pipeline test #{test.id}: " <>
              inspect(error)
          )

          {:noreply,
           NotificationHelpers.notify_error(
             socket,
             "The test could not be deleted: #{NotificationHelpers.format_ash_error(error)}"
           )}
      end
    else
      {:refused, message} -> {:noreply, NotificationHelpers.notify_error(socket, message)}
      nil -> {:noreply, missing(socket, "tests_delete", id)}
    end
  end

  # The preview's Save as pipeline test: its exchange, owned by the
  # pipeline being edited (FR-013). The panel opens on the new test.
  def handle_event("save_pipeline_test", _params, socket) do
    %{current_user: user, tenant_id: tenant_id, pipeline: pipeline} = socket.assigns
    exchange_id = socket.assigns[:preview_exchange_id]

    if pipeline.id && exchange_id do
      {socket, result} =
        SavePipelineTest.save(socket, exchange_id, pipeline.id, user, tenant_id,
          source: "PipelinesLive.Editor",
          link: false,
          return: :result
        )

      case result do
        {:ok, _test} ->
          {:noreply,
           socket |> assign(show_tests: true, tests_list: nil) |> load() |> load_schedule()}

        {:error, _message} ->
          {:noreply, socket}
      end
    else
      Logger.warning(
        "PipelinesLive.TestsPanel: save_pipeline_test without a saved pipeline and an exchange"
      )

      {:noreply, socket}
    end
  end

  # ── the schedule (spec 067 S8, FR-034) ──────────────────────────────────
  #
  # The saved pipeline's schedule. Opening the form reads the role again,
  # and so does every write: hiding the controls stops nobody from pushing
  # an event, and a role can change while the editor is open.

  def handle_event("tests_schedule_edit", _params, socket) do
    case access(socket, "tests_schedule_edit", "change test schedules") do
      :granted ->
        form = TestSchedule.new_form(socket.assigns.tests_schedule)
        {:noreply, assign(socket, :tests_schedule_form, form)}

      {:refused, message} ->
        {:noreply, NotificationHelpers.notify_error(socket, message)}
    end
  end

  def handle_event("tests_schedule_change", %{"schedule" => params}, socket) do
    if socket.assigns.tests_schedule_form do
      {:noreply, assign(socket, :tests_schedule_form, TestSchedule.validate(params))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("tests_schedule_toggle", _params, socket) do
    case socket.assigns.tests_schedule_form do
      nil ->
        {:noreply, socket}

      form ->
        {:noreply, assign(socket, :tests_schedule_form, TestSchedule.toggle_enabled(form))}
    end
  end

  def handle_event("tests_schedule_cancel", _params, socket),
    do: {:noreply, assign(socket, :tests_schedule_form, nil)}

  def handle_event("tests_schedule_save", %{"schedule" => params}, socket) do
    %{current_user: user, tenant_id: tenant_id, pipeline: pipeline} = socket.assigns

    with :granted <- access(socket, "tests_schedule_save", "change test schedules"),
         id when not is_nil(id) <- pipeline.id do
      case TestSchedule.save(
             socket.assigns.tests_schedule,
             {:pipeline, id},
             params,
             user,
             tenant_id
           ) do
        {:ok, schedule} ->
          {:noreply,
           socket
           |> assign(tests_schedule: schedule, tests_schedule_form: nil)
           |> NotificationHelpers.notify_success("Saved the test schedule")}

        {:error, form} ->
          # Logged by `TestSchedule.save/5`.
          {:noreply, assign(socket, :tests_schedule_form, form)}
      end
    else
      {:refused, message} ->
        {:noreply, NotificationHelpers.notify_error(socket, message)}

      nil ->
        Logger.warning("PipelinesLive.TestsPanel: tests_schedule_save on an unsaved pipeline")
        {:noreply, socket}
    end
  end

  def handle_event("tests_schedule_remove", _params, socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    with :granted <- access(socket, "tests_schedule_remove", "change test schedules"),
         %{} = schedule <- socket.assigns.tests_schedule do
      case TestSchedule.remove(schedule, user, tenant_id) do
        :ok ->
          {:noreply,
           socket
           |> assign(tests_schedule: nil, tests_schedule_form: nil)
           |> NotificationHelpers.notify_success("Removed the test schedule")}

        {:error, error} ->
          # Logged by `TestSchedule.remove/3`.
          {:noreply,
           NotificationHelpers.notify_error(
             socket,
             "The schedule could not be removed: #{NotificationHelpers.format_ash_error(error)}"
           )}
      end
    else
      {:refused, message} ->
        {:noreply, NotificationHelpers.notify_error(socket, message)}

      nil ->
        Logger.warning("PipelinesLive.TestsPanel ignored tests_schedule_remove: no schedule")
        {:noreply, NotificationHelpers.notify_error(socket, "That schedule is no longer there")}
    end
  end

  # The saved pipeline's schedule, read once per editor session.
  defp load_schedule(%{assigns: %{tests_schedule_loaded: true}} = socket), do: socket

  defp load_schedule(socket) do
    %{current_user: user, tenant_id: tenant_id, pipeline: pipeline} = socket.assigns

    assign(socket,
      tests_schedule: TestSchedule.for_pipeline(pipeline.id, tenant_id, user),
      tests_schedule_loaded: pipeline.id != nil
    )
  end

  defp destroy(test, user, tenant_id) do
    case PipelineTest.destroy(test, actor: user, tenant: tenant_id) do
      :ok -> :ok
      {:ok, _destroyed} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp access(socket, event, action \\ "change tests") do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        :granted

      access ->
        TestWriteAccess.log_refusal("PipelinesLive.TestsPanel #{event}", user, tenant_id, access)
        {:refused, TestWriteAccess.refusal_message(access, action)}
    end
  end

  # The result Accept takes: this panel's latest run of the test, none
  # before it ran.
  defp run_result(socket, test) do
    case Map.get(socket.assigns.tests_results, test.id) do
      %{} = result -> {:ok, result}
      nil -> :not_run
    end
  end

  defp missing(socket, event, id) do
    Logger.warning("PipelinesLive.TestsPanel ignored #{event}: no test #{inspect(id)} listed")
    NotificationHelpers.notify_error(socket, "That test is no longer there")
  end

  defp missing_test(socket, id), do: {:missing, missing(socket, "tests_check_staleness", id)}

  defp find(socket, id),
    do: Enum.find(socket.assigns.tests_list || [], &(to_string(&1.id) == id))

  @doc """
  The pipeline's tests changed elsewhere (saved in the pipeline test
  editor): an open panel reads them again, a closed one on opening.
  """
  def reload(socket) do
    socket = assign(socket, :tests_list, nil)
    if socket.assigns[:show_tests], do: load(socket), else: socket
  end

  # The pipeline's tests, read once until something changes them.
  defp load(%{assigns: %{tests_list: list}} = socket) when is_list(list), do: socket

  defp load(socket) do
    %{current_user: user, tenant_id: tenant_id, pipeline: pipeline} = socket.assigns

    case pipeline.id &&
           PipelineTest.list_for_pipeline(pipeline.id, actor: user, tenant: tenant_id) do
      nil ->
        assign(socket, :tests_list, [])

      {:ok, tests} ->
        socket
        |> assign(:tests_list, Enum.sort_by(tests, & &1.inserted_at, DateTime))
        |> load_saved()
        |> reload_updates()

      {:error, error} ->
        Logger.error(
          "PipelinesLive.TestsPanel: could not read the tests of pipeline #{pipeline.id}: " <>
            inspect(error)
        )

        socket
        |> assign(:tests_list, [])
        |> NotificationHelpers.notify_error("The pipeline's tests could not be read")
    end
  end

  # The latest stored result of each test (FR-040).
  defp load_saved(socket) do
    case socket.assigns.pipeline.id do
      nil ->
        assign(socket, :tests_saved, %{})

      id ->
        assign(
          socket,
          :tests_saved,
          PipelineTests.latest_results([to_string(id)], socket.assigns.tenant_id)
        )
    end
  end

  @doc """
  The pending staleness updates of each listed test (spec 067 S7), read
  again; the editor calls it when the page says they changed.
  """
  def reload_updates(%{assigns: %{tests_list: tests}} = socket) when is_list(tests) do
    ids = Enum.map(tests, &to_string(&1.id))
    assign(socket, :tests_updates, PipelineTests.update_counts(ids, socket.assigns.tenant_id))
  end

  def reload_updates(socket), do: socket

  # A test's stored results, newest first (FR-041), and, with
  # `version_history`, who saved each version they ran against.
  defp load_history(socket, test) do
    %{tenant_id: tenant_id} = socket.assigns
    rows = PipelineTests.history(test, tenant_id)

    socket
    |> update(:tests_history, &Map.put(&1, test.id, rows))
    |> load_versions(rows)
  end

  defp reload_open_histories(socket) do
    Enum.reduce(socket.assigns.tests_history_open, socket, fn id, acc ->
      case find(acc, to_string(id)) do
        nil -> acc
        test -> load_history(acc, test)
      end
    end)
  end

  defp load_versions(socket, rows) do
    known = socket.assigns.tests_versions

    ids =
      for %{pipeline_version_id: id} <- rows,
          id != nil,
          not Map.has_key?(known, id),
          uniq: true,
          do: id

    if ids == [] or not AlterneraProxy.Licensing.feature_enabled?(:version_history) do
      socket
    else
      assign(socket, :tests_versions, Map.merge(known, version_authors(ids, socket)))
    end
  end

  # Who saved each version: its paper-trail actor, by name or email.
  defp version_authors(ids, socket) do
    tenant_id = socket.assigns.tenant_id

    with {:ok, versions} <-
           Pipeline.Version
           |> Ash.Query.filter(id in ^ids)
           |> Ash.Query.select([:id, :user_id])
           |> Ash.read(tenant: tenant_id, authorize?: false),
         user_ids = versions |> Enum.map(& &1.user_id) |> Enum.reject(&is_nil/1),
         {:ok, users} <- read_users(user_ids) do
      names = Map.new(users, &{&1.id, &1.name || to_string(&1.email)})
      Map.new(versions, &{&1.id, %{saved_by: names[&1.user_id]}})
    else
      {:error, error} ->
        Logger.error(
          "PipelinesLive.TestsPanel: could not read who saved versions #{inspect(ids)}: " <>
            inspect(error)
        )

        %{}
    end
  end

  defp read_users([]), do: {:ok, []}

  defp read_users(ids) do
    User
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :name, :email])
    |> Ash.read(authorize?: false)
  end

  # ── auto-test ──────────────────────────────────────────────────────────

  @doc """
  A change to the draft, at one of the editor's change points: with
  auto-test on, schedules a run of all the enabled tests after the
  debounce (`:pipeline_autotest_debounce_ms`, 500 ms). A newer change
  takes a new token, so the earlier scheduled run finds itself stale in
  `auto_due/2` and does nothing.
  """
  def draft_changed(%{assigns: %{tests_auto: true}} = socket) do
    token = socket.assigns.tests_auto_token + 1
    send_update_after(socket.assigns.myself, %{tests_auto_due: token}, debounce_ms())
    assign(socket, tests_auto_token: token, tests_auto_pending: true)
  end

  def draft_changed(socket), do: socket

  @doc "The debounced run `draft_changed/1` scheduled, if no change came after it."
  def auto_due(socket, token) do
    if socket.assigns.tests_auto and token == socket.assigns.tests_auto_token do
      socket |> assign(:tests_auto_pending, false) |> run_all(:auto)
    else
      socket
    end
  end

  defp debounce_ms, do: Application.get_env(:alternera_proxy, :pipeline_autotest_debounce_ms, 500)

  # ── running ────────────────────────────────────────────────────────────

  defp run_all(socket, trigger) do
    socket = load(socket)
    tests = Enum.filter(socket.assigns.tests_list || [], &(&1.enabled != false))
    run(socket, tests, :all, trigger)
  end

  defp run(socket, tests, what, trigger \\ :manual)

  defp run(socket, [], _what, _trigger), do: socket

  defp run(socket, tests, what, trigger) do
    tenant_id = socket.assigns.tenant_id
    draft = draft_pipeline(socket)
    generation = socket.assigns.tests_generation + 1

    # A draft run starting: `trigger` is :auto for auto-test, else :manual.
    :telemetry.execute(
      [:alternera_proxy, :pipeline_tests, :draft_run],
      %{tests: length(tests)},
      %{pipeline_id: socket.assigns.pipeline.id, trigger: trigger}
    )

    socket
    |> assign(tests_running: what, tests_generation: generation)
    |> start_async(:tests, fn ->
      pipelines = draft_pipelines(PipelineTests.tenant_pipelines(tenant_id), draft)

      {generation,
       Map.new(tests, &{&1.id, PipelineTests.run(&1, tenant_id, pipelines: pipelines)})}
    end)
  end

  @doc "The `:tests` run's result, delegated by the editor's `handle_async/3`."
  def handle_async(:tests, {:ok, {generation, results}}, socket) do
    if generation == socket.assigns.tests_generation do
      {:noreply,
       socket
       |> assign(:tests_results, Map.merge(socket.assigns.tests_results, results))
       |> assign(:tests_running, nil)}
    else
      Logger.info("PipelinesLive.TestsPanel dropped test results from an earlier run")
      {:noreply, socket}
    end
  end

  def handle_async(:tests_saved_run, {:ok, {:ok, _run, results}}, socket) do
    socket =
      socket
      |> assign(:tests_saving, false)
      |> load_saved()
      |> reload_open_histories()

    message =
      case results do
        [] -> "No enabled tests to run"
        results -> "Ran and stored the saved pipeline's tests: #{TestStatus.summary(results)}"
      end

    {:noreply, NotificationHelpers.notify_success(socket, message)}
  end

  def handle_async(:tests_saved_run, {:ok, {:error, error}}, socket) do
    # Logged by `run_scope/3` too, with the step that failed.
    Logger.error(
      "PipelinesLive.TestsPanel: the stored run of pipeline #{socket.assigns.pipeline.id} " <>
        "failed: #{inspect(error)}"
    )

    {:noreply,
     socket
     |> assign(:tests_saving, false)
     |> NotificationHelpers.notify_error("The tests could not be run or stored")}
  end

  def handle_async(:tests_saved_run, {:exit, reason}, socket) do
    Logger.error(
      "PipelinesLive.TestsPanel: the stored run of pipeline #{socket.assigns.pipeline.id} " <>
        "exited: #{inspect(reason)}"
    )

    {:noreply,
     socket
     |> assign(:tests_saving, false)
     |> NotificationHelpers.notify_error("The tests could not run")}
  end

  def handle_async(:tests_staleness, {:ok, {test_id, result}}, socket) do
    socket = socket |> assign(:tests_staleness_checking, nil) |> reload_updates()

    cond do
      # Switched off after the button was drawn: nothing was checked.
      result[:disabled] == true ->
        {:noreply,
         NotificationHelpers.notify_info(
           socket,
           "Staleness checks for pipeline tests are off in this tenant's settings"
         )}

      result[:test_found] == true ->
        if (result[:errors] || 0) > 0 do
          Logger.warning(
            "PipelinesLive.TestsPanel: the staleness check of pipeline test #{test_id} " <>
              "could not check every stub: #{inspect(result)}"
          )
        end

        count = Map.get(socket.assigns.tests_updates, to_string(test_id), 0)
        {:noreply, NotificationHelpers.notify_info(socket, updates_found(count))}

      true ->
        Logger.error(
          "PipelinesLive.TestsPanel: the staleness check of pipeline test #{test_id} " <>
            "found no test: #{inspect(result)}"
        )

        {:noreply, NotificationHelpers.notify_error(socket, "The test could not be checked")}
    end
  end

  def handle_async(:tests_staleness, {:exit, reason}, socket) do
    Logger.error("PipelinesLive.TestsPanel: a staleness check exited: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:tests_staleness_checking, nil)
     |> NotificationHelpers.notify_error("The staleness check failed")}
  end

  def handle_async(:tests, {:exit, reason}, socket) do
    Logger.error(
      "PipelinesLive.TestsPanel: the test run of pipeline #{socket.assigns.pipeline.id} " <>
        "exited: #{inspect(reason)}"
    )

    {:noreply,
     socket
     |> assign(:tests_running, nil)
     |> NotificationHelpers.notify_error("The tests could not run")}
  end

  defp updates_found(0), do: "No updates found"
  defp updates_found(1), do: "1 update found"
  defp updates_found(n), do: "#{n} updates found"

  # The pipeline as the editor holds it, in stored form: the preview's
  # pipeline, plus the priority and the enabled switch, which decide
  # where it stands in the cascade and whether it runs.
  defp draft_pipeline(socket) do
    form = socket.assigns.form.source

    [:priority, :enabled]
    |> Enum.map(&{&1, Ecto.Changeset.get_field(form, &1)})
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
    |> then(&Map.merge(Save.preview_pipeline(socket), &1))
  end

  @doc """
  `pipelines` (stored form) with the entry of `draft`'s id merged with
  the draft: the cascade a draft run tests.
  """
  @spec draft_pipelines([map()], map()) :: [map()]
  def draft_pipelines(pipelines, %{id: id} = draft) do
    Enum.map(pipelines, fn pipeline ->
      if to_string(pipeline.id) == to_string(id), do: Map.merge(pipeline, draft), else: pipeline
    end)
  end

  # ── rendering ──────────────────────────────────────────────────────────

  @doc """
  The Tests toggle in the editor's heading, beside History. With
  auto-test on it carries the badge `auto_status/1` describes, in words
  (a passing count says "passing" to a screen reader).
  """
  attr :open, :boolean, required: true
  attr :status, :any, default: nil, doc: "`auto_status/1`, nil without a badge"
  attr :target, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def toggle(assigns) do
    ~H"""
    <button
      type="button"
      id={@dom_prefix <> "pipeline-tests-toggle"}
      phx-click="toggle_tests"
      phx-target={@target}
      aria-pressed={to_string(@open)}
      class={[
        "inline-flex items-center px-2 py-1 text-xs font-medium rounded-md transition-colors",
        @open && "alternera-pill-indigo",
        !@open &&
          "bg-gray-100 text-gray-600 hover:bg-gray-200 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600"
      ]}
    >
      <.icon name="hero-check-badge" class="w-3.5 h-3.5 mr-1" /> Tests
      <.auto_badge :if={@status} status={@status} dom_prefix={@dom_prefix} />
    </button>
    """
  end

  attr :status, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  defp auto_badge(%{status: :running} = assigns) do
    ~H"""
    <span
      id={@dom_prefix <> "pipeline-tests-auto-badge"}
      data-status="running"
      class="alternera-pill alternera-pill-gray ml-1.5 inline-flex items-center"
    >
      <.icon name="hero-arrow-path" class="w-3 h-3 mr-0.5 animate-spin" /> running…
    </span>
    """
  end

  defp auto_badge(%{status: {:passing, count}} = assigns) do
    assigns = assign(assigns, :count, count)

    ~H"""
    <span
      id={@dom_prefix <> "pipeline-tests-auto-badge"}
      data-status="passing"
      class={["alternera-pill ml-1.5", StatusColours.status_pill(:passed)]}
    >
      {@count} <span aria-hidden="true">✓</span><span class="sr-only">passing</span>
    </span>
    """
  end

  defp auto_badge(%{status: {:failing, count}} = assigns) do
    assigns = assign(assigns, :count, count)

    ~H"""
    <span
      id={@dom_prefix <> "pipeline-tests-auto-badge"}
      data-status="failing"
      class={["alternera-pill ml-1.5", StatusColours.status_pill(:failed)]}
    >
      {@count} failing
    </span>
    """
  end

  defp auto_badge(%{status: :not_run} = assigns) do
    ~H"""
    <span
      id={@dom_prefix <> "pipeline-tests-auto-badge"}
      data-status="not_run"
      class="alternera-pill alternera-pill-gray ml-1.5"
    >
      not run
    </span>
    """
  end

  @doc """
  The Tests toggle's badge from the editor's assigns: nil with auto-test
  off or no enabled tests, `:running` while a run waits or runs,
  `{:failing, n}` when any enabled test's draft result is not a pass
  (a disabled pipeline's aside), `{:passing, n}`, or `:not_run`.
  """
  def auto_status(%{tests_auto: false}), do: nil

  def auto_status(%{tests_running: running, tests_auto_pending: pending})
      when running != nil or pending,
      do: :running

  def auto_status(%{tests_list: tests, tests_results: results}) do
    outcomes =
      for test <- tests || [],
          test.enabled != false,
          result = results[test.id],
          do: result.outcome

    failing = Enum.count(outcomes, &(&1 not in [:passed, :disabled]))
    passing = Enum.count(outcomes, &(&1 == :passed))

    cond do
      Enum.all?(tests || [], &(&1.enabled == false)) -> nil
      failing > 0 -> {:failing, failing}
      passing > 0 -> {:passing, passing}
      true -> :not_run
    end
  end

  @doc "The panel, under the editor's columns."
  attr :tests, :list, default: nil
  attr :results, :map, required: true
  attr :running, :any, default: nil
  attr :saved, :map, default: %{}, doc: "the latest stored result per test id"
  attr :saving, :boolean, default: false, doc: "a Run and save is running"
  attr :history_open, :any, default: MapSet.new()
  attr :history, :map, default: %{}
  attr :versions, :map, default: %{}, doc: "who saved each version, by version id"
  attr :licensed, :boolean, default: false, doc: "`version_history`: who saved, and the link"
  attr :timezone, :string, default: "UTC"
  attr :can_write, :boolean, default: false
  attr :masked, :boolean, default: true
  attr :auto, :boolean, default: false, doc: "auto-test is on"
  attr :schedule, :any, default: nil, doc: "the pipeline's `PipelineTestSchedule`, or nil"
  attr :schedule_form, :any, default: nil, doc: "the schedule form while it is open"

  attr :schedule_licensed, :boolean,
    default: true,
    doc: "`scheduled_pipeline_tests`: without it a note says the schedule waits for licensing"

  attr :updates, :map, default: %{}, doc: "pending staleness updates per test id"

  attr :staleness_licensed, :boolean,
    default: false,
    doc:
      "`test_staleness`, and the tenant's pipeline test checks on " <>
        "(`pipeline_test_staleness_enabled`): Check staleness is offered"

  attr :staleness_checking, :any, default: nil, doc: "the test whose staleness check runs"

  attr :workbench, :boolean,
    default: false,
    doc: "the Workbench is on: a test's pencil and New test open the test editor there"

  attr :pipeline_id, :any, default: nil, doc: "the pipeline's id, which New test opens with"
  attr :target, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def panel(assigns) do
    assigns =
      assign(assigns, :summary, summary_line(assigns.tests, assigns.saved, assigns.results))

    ~H"""
    <section
      id={@dom_prefix <> "pipeline-tests"}
      class="mt-6 border-t border-gray-200 dark:border-gray-700 pt-6"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h4 class="text-sm font-semibold text-gray-900 dark:text-gray-100">
          Tests <.help_link topic={:pipeline_tests} />
        </h4>
        <div class="flex items-center gap-2">
          <div class="flex items-center gap-1.5 mr-1">
            <.switch_button
              id={@dom_prefix <> "pipeline-tests-auto"}
              checked={@auto}
              phx-click="tests_toggle_auto"
              phx-target={@target}
              aria-label="Auto-test"
              title="Run the tests on every change to the draft"
            />
            <label
              for={@dom_prefix <> "pipeline-tests-auto"}
              class="text-xs font-medium text-gray-700 dark:text-gray-200 cursor-pointer"
            >
              Auto-test
            </label>
          </div>
          <span
            :if={@running}
            id={@dom_prefix <> "pipeline-tests-running"}
            role="status"
            class="inline-flex items-center text-xs text-gray-500 dark:text-gray-300"
          >
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1 animate-spin" /> Running…
          </span>
          <button
            :if={@can_write and stored_failing(@saved) > 0}
            type="button"
            id={@dom_prefix <> "pipeline-tests-review"}
            phx-click="tests_review"
            phx-target={@target}
            title="Review the tests whose latest stored run failed, one by one"
            class="alternera-btn alternera-btn-outline alternera-btn-xs"
          >
            <.icon name="hero-clipboard-document-check" class="w-3.5 h-3.5 mr-1" /> Review failures
          </button>
          <button
            :if={@can_write and map_size(@updates) > 0}
            type="button"
            id={@dom_prefix <> "pipeline-tests-review-updates"}
            phx-click="tests_review_updates"
            phx-target={@target}
            title="Review the changes newer traffic shows in the tests' saved answers, one by one"
            class="alternera-btn alternera-btn-outline alternera-btn-xs"
          >
            <.icon name="hero-arrow-path-rounded-square" class="w-3.5 h-3.5 mr-1" />
            Review {updates_text(Enum.sum(Map.values(@updates)))}
          </button>
          <button
            type="button"
            id={@dom_prefix <> "pipeline-tests-run-saved"}
            phx-click="tests_run_saved"
            phx-target={@target}
            disabled={@saving or @tests in [nil, []]}
            title="Run the tests on the pipeline as saved, and store the results"
            class="alternera-btn alternera-btn-outline alternera-btn-xs"
          >
            <.icon
              name={if @saving, do: "hero-arrow-path", else: "hero-archive-box-arrow-down"}
              class={["w-3.5 h-3.5 mr-1", @saving && "animate-spin"]}
            /> Run and save
          </button>
          <%!-- `data-workbench-open`: the Workbench's hook opens the
                pipeline test editor as a tab (`Workbench.PipelineTestEditorItem`).
                A viewer who sees recorded values masked edits nothing. --%>
          <button
            :if={@workbench and @can_write and not @masked and @pipeline_id != nil}
            type="button"
            id={@dom_prefix <> "pipeline-tests-new"}
            data-workbench-open={"pipeline-test:new?" <> URI.encode_query(%{"pipeline" => @pipeline_id})}
            title="Write a test of this pipeline by hand"
            class="alternera-btn alternera-btn-outline alternera-btn-xs"
          >
            <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> New test
          </button>
          <button
            type="button"
            id={@dom_prefix <> "pipeline-tests-run-all"}
            phx-click="tests_run_all"
            phx-target={@target}
            disabled={@running != nil or @tests in [nil, []]}
            class="alternera-btn alternera-btn-primary alternera-btn-xs"
          >
            <.icon name="hero-play" class="w-3.5 h-3.5 mr-1" /> Run all
          </button>
        </div>
      </div>
      <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
        <strong>Run all</strong>
        and <strong>Run</strong>
        test the pipeline as it stands in the editor, saved or not, on each test's recorded request and answers; the draft's results are not stored.
        <strong>Run and save</strong>
        tests the pipeline as saved and stores the results, as the Pipelines page does. Nothing is sent either way.
        <strong>Auto-test</strong>
        runs all the tests on the draft after every change, unstored.
      </p>

      <.schedule
        dom_prefix={@dom_prefix}
        schedule={@schedule}
        no_tests={@tests == []}
        form={@schedule_form}
        licensed={@schedule_licensed}
        can_write={@can_write}
        timezone={@timezone}
        target={@target}
      />
      <p
        :if={@summary}
        id={@dom_prefix <> "pipeline-tests-summary"}
        class="mt-2 text-xs font-medium text-gray-700 dark:text-gray-200"
      >
        {@summary}
      </p>

      <p
        :if={@tests == []}
        id={@dom_prefix <> "pipeline-tests-empty"}
        class="mt-3 text-sm text-gray-600 dark:text-gray-300"
      >
        No tests yet. Pick <strong>Save as pipeline test</strong>
        in the Actions menu of an exchange this pipeline ran on, in the monitor or in Search, or in the header of the preview here.
      </p>

      <ul
        :if={@tests not in [nil, []]}
        id={@dom_prefix <> "pipeline-tests-list"}
        class="mt-3 divide-y divide-gray-100 dark:divide-gray-800"
      >
        <.test_row
          :for={test <- @tests}
          test={test}
          result={Map.get(@results, test.id)}
          saved={Map.get(@saved, to_string(test.id))}
          history_open={MapSet.member?(@history_open, test.id)}
          history={Map.get(@history, test.id)}
          versions={@versions}
          licensed={@licensed}
          timezone={@timezone}
          running={@running in [:all, test.id]}
          busy={@running != nil}
          can_write={@can_write}
          masked={@masked}
          updates={Map.get(@updates, to_string(test.id), 0)}
          can_check={@can_write and @staleness_licensed}
          checking={@staleness_checking == test.id}
          checking_any={@staleness_checking != nil}
          workbench={@workbench}
          target={@target}
        />
      </ul>
    </section>
    """
  end

  attr :schedule, :any, default: nil
  attr :form, :any, default: nil
  attr :licensed, :boolean, required: true
  attr :can_write, :boolean, required: true
  attr :timezone, :string, required: true
  attr :target, :any, required: true
  attr :no_tests, :boolean, default: false, doc: "the pipeline has no tests"
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  # The saved pipeline's schedule (FR-034): read-only for a member who may
  # not write tests, else with Set, Edit and Remove. With no tests Set is
  # off: a schedule runs the tests. One already set stays editable.
  defp schedule(assigns) do
    ~H"""
    <div
      id={@dom_prefix <> "pipeline-tests-schedule"}
      class="mt-3 rounded-md border border-gray-200 dark:border-gray-700 p-3"
    >
      <div class="flex flex-wrap items-center gap-2">
        <span class="inline-flex items-center gap-1 text-xs font-semibold text-gray-900 dark:text-gray-100">
          <.icon name="hero-clock" class="w-3.5 h-3.5" /> Schedule
        </span>
        <TestSchedule.summary
          :if={is_nil(@form)}
          id={@dom_prefix <> "pipeline-tests-schedule-summary"}
          schedule={@schedule}
          timezone={@timezone}
        />
        <div :if={@can_write && is_nil(@form)} class="ml-auto flex items-center gap-2">
          <button
            type="button"
            id={@dom_prefix <> "pipeline-tests-schedule-edit"}
            phx-click="tests_schedule_edit"
            phx-target={@target}
            disabled={@no_tests and is_nil(@schedule)}
            title={
              if(@no_tests and is_nil(@schedule),
                do: "Add a test first: a schedule runs the pipeline's tests"
              )
            }
            class="alternera-btn alternera-btn-outline alternera-btn-xs"
          >
            {if @schedule, do: "Edit schedule", else: "Set schedule"}
          </button>
          <button
            :if={@schedule}
            type="button"
            id={@dom_prefix <> "pipeline-tests-schedule-remove"}
            phx-click="tests_schedule_remove"
            phx-target={@target}
            data-confirm="Remove this pipeline's test schedule?"
            class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
          >
            Remove
          </button>
        </div>
      </div>
      <TestSchedule.schedule_form
        :if={@can_write && @form}
        id={@dom_prefix <> "pipeline-tests-schedule-form"}
        form={@form}
        on_change="tests_schedule_change"
        on_submit="tests_schedule_save"
        on_toggle="tests_schedule_toggle"
        on_cancel="tests_schedule_cancel"
        target={@target}
      />
      <TestSchedule.licence_note
        :if={!@licensed && (@schedule != nil or @can_write)}
        id={@dom_prefix <> "pipeline-tests-schedule-licence"}
        class="mt-2"
      />
    </div>
    """
  end

  attr :test, :map, required: true
  attr :result, :map, default: nil
  attr :saved, :map, default: nil
  attr :history_open, :boolean, default: false
  attr :history, :list, default: nil
  attr :versions, :map, default: %{}
  attr :licensed, :boolean, default: false
  attr :timezone, :string, default: "UTC"
  attr :running, :boolean, required: true
  attr :busy, :boolean, required: true
  attr :can_write, :boolean, required: true
  attr :masked, :boolean, default: true
  attr :updates, :integer, default: 0
  attr :can_check, :boolean, default: false
  attr :checking, :boolean, default: false
  attr :checking_any, :boolean, default: false
  attr :workbench, :boolean, default: false
  attr :target, :any, required: true

  defp test_row(assigns) do
    assigns =
      assigns
      |> assign(:dom_id, "pipeline-test-#{assigns.test.id}")
      |> assign(:outcome, assigns.result && assigns.result.outcome)
      |> assign(:saved_outcome, assigns.saved && assigns.saved.outcome)

    ~H"""
    <li id={@dom_id} class="py-3">
      <div class="flex flex-wrap items-center gap-2">
        <span class="font-medium text-sm text-gray-900 dark:text-gray-100">{@test.name}</span>
        <span class="font-mono text-xs text-gray-600 dark:text-gray-300 break-all">
          {input_method(@test)} {input_path(@test)}
        </span>
        <span :if={@test.enabled == false} class="alternera-pill alternera-pill-gray">disabled</span>
        <span class="text-xs text-gray-500 dark:text-gray-300">saved</span>
        <span
          id={"#{@dom_id}-saved"}
          data-outcome={@saved_outcome || "not_run"}
          title={@saved && "Latest stored run: #{format_time(@saved.inserted_at, @timezone)}"}
          class={["alternera-pill", outcome_pill(@saved_outcome)]}
        >
          {outcome_label(@saved_outcome)}
        </span>
        <span class="text-xs text-gray-500 dark:text-gray-300">draft</span>
        <span
          id={"#{@dom_id}-outcome"}
          data-outcome={@outcome || "not_run"}
          class={["alternera-pill", outcome_pill(@outcome)]}
        >
          {outcome_label(@outcome)}
        </span>
        <span :if={@running} class="text-xs text-gray-500 dark:text-gray-300">running…</span>
        <span
          :if={@updates > 0}
          id={"#{@dom_id}-updates"}
          data-updates={@updates}
          title="Newer recorded traffic answers differently from a saved answer of this test"
          class="alternera-pill alternera-pill-amber"
        >
          {updates_text(@updates)}
        </span>
        <div class="ml-auto flex items-center gap-2">
          <button
            type="button"
            id={"#{@dom_id}-history-toggle"}
            phx-click="tests_toggle_history"
            phx-value-id={@test.id}
            phx-target={@target}
            aria-expanded={to_string(@history_open)}
            aria-controls={"#{@dom_id}-history"}
            class="inline-flex items-center gap-1 text-xs text-gray-600 hover:text-gray-900 dark:text-gray-300 dark:hover:text-white"
          >
            <.disclosure_chevron open={@history_open} size={:sm} /> History
          </button>
          <button
            type="button"
            id={"#{@dom_id}-run"}
            phx-click="tests_run"
            phx-value-id={@test.id}
            phx-target={@target}
            disabled={@busy}
            class="alternera-btn alternera-btn-outline alternera-btn-xs"
          >
            <.icon name="hero-play" class="w-3.5 h-3.5 mr-1" /> Run
          </button>
          <button
            :if={@can_check}
            type="button"
            id={"#{@dom_id}-staleness"}
            phx-click="tests_check_staleness"
            phx-value-id={@test.id}
            phx-target={@target}
            disabled={@checking_any}
            title="Compare the test's saved answers with newer recorded traffic"
            class="alternera-btn alternera-btn-outline alternera-btn-xs"
          >
            <.icon
              name={if @checking, do: "hero-arrow-path", else: "hero-magnifying-glass"}
              class={["w-3.5 h-3.5 mr-1", @checking && "animate-spin"]}
            /> Check staleness
          </button>
          <button
            :if={@can_write && @outcome == :failed}
            type="button"
            id={"#{@dom_id}-accept"}
            phx-click="tests_accept"
            phx-value-id={@test.id}
            phx-target={@target}
            disabled={@busy}
            data-confirm="Make this run's result the test's expectations? It is the result of the pipeline as it stands in the editor, saved or not."
            class="alternera-btn alternera-btn-warning alternera-btn-xs"
          >
            Accept new result
          </button>
          <button
            :if={@workbench and @can_write}
            type="button"
            id={"#{@dom_id}-edit"}
            data-workbench-open={"pipeline-test:#{@test.id}"}
            title="Edit the test"
            aria-label="Edit the test"
            class="alternera-icon-btn"
          >
            <.icon name="hero-pencil-square" class="w-4 h-4" />
          </button>
          <button
            :if={@can_write}
            type="button"
            id={"#{@dom_id}-delete"}
            phx-click="tests_delete"
            phx-value-id={@test.id}
            phx-target={@target}
            data-confirm={"Delete test #{@test.name}?"}
            title="Delete the test"
            aria-label="Delete the test"
            class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
          >
            <.icon name="hero-trash" class="w-3.5 h-3.5" />
          </button>
        </div>
      </div>

      <.callout
        :if={redacted_headers(@test) != []}
        id={"#{@dom_id}-redacted"}
        kind={:warning}
        size={:sm}
        class="mt-2"
      >
        <:title>Recorded as [REDACTED]</:title>
        <p>
          A step reads {Enum.join(redacted_headers(@test), ", ")}, which the recording stored as [REDACTED]. The test runs on that placeholder, not on the value the client sent.
        </p>
      </.callout>

      <.result_detail
        :if={@result}
        dom_id={@dom_id}
        result={@result}
        masked={@masked}
        tenant_id={@test.tenant_id}
        test={@test}
      />

      <.history
        :if={@history_open}
        dom_id={@dom_id}
        rows={@history || []}
        versions={@versions}
        licensed={@licensed}
        timezone={@timezone}
        target={@target}
      />
    </li>
    """
  end

  attr :dom_id, :string, required: true
  attr :rows, :list, required: true
  attr :versions, :map, required: true
  attr :licensed, :boolean, required: true
  attr :timezone, :string, required: true
  attr :target, :any, required: true

  # A test's stored results, newest first (FR-041).
  defp history(assigns) do
    ~H"""
    <div id={"#{@dom_id}-history"} class="mt-2 pl-5">
      <p :if={@rows == []} class="text-xs text-gray-500 dark:text-gray-300">
        No stored runs yet. <strong>Run and save</strong>
        here, or <strong>Run all tests</strong>
        on the Pipelines page, stores one; a draft run is not stored.
      </p>
      <ol :if={@rows != []} class="space-y-1">
        <li
          :for={row <- @rows}
          id={"#{@dom_id}-history-#{row.id}"}
          class="flex flex-wrap items-center gap-2 text-xs text-gray-700 dark:text-gray-300"
        >
          <span class="tabular-nums">{format_time(row.run_at, @timezone)}</span>
          <span data-outcome={row.outcome} class={["alternera-pill", outcome_pill(row.outcome)]}>
            {outcome_label(row.outcome)}
          </span>
          <span data-version={row.version}>
            {version_text(row, @timezone)}
          </span>
          <span :if={by = @licensed && @versions[row.pipeline_version_id][:saved_by]}>
            by {by}
          </span>
          <button
            :if={@licensed && row.pipeline_version_id}
            type="button"
            id={"#{@dom_id}-history-#{row.id}-version"}
            phx-click="tests_show_version"
            phx-value-version={row.pipeline_version_id}
            phx-target={@target}
            class="text-indigo-600 hover:text-indigo-800 dark:text-indigo-400 dark:hover:text-indigo-300 underline"
          >
            Changes
          </button>
        </li>
      </ol>
    </div>
    """
  end

  defp version_text(%{version: nil}, _timezone), do: "unsaved version"

  defp version_text(%{version: n, version_saved_at: nil}, _timezone), do: "version #{n}"

  defp version_text(%{version: n, version_saved_at: at}, timezone),
    do: "version #{n}, saved #{format_time(at, timezone)}"

  # "Saved: 3 passing · Draft: 1 failing" (FR-040), over the enabled
  # tests; nil before the tests are read or when there are none.
  @failing_outcomes [:failed, :stopped_matching, :answered_by_another, :error]

  # The tests whose latest stored run failed, as the review's queue counts them.
  defp updates_text(1), do: "1 update"
  defp updates_text(n), do: "#{n} updates"

  defp stored_failing(saved),
    do: Enum.count(saved, fn {_id, result} -> result[:outcome] in @failing_outcomes end)

  defp summary_line(tests, saved, results) when is_list(tests) and tests != [] do
    ids = for test <- tests, test.enabled != false, do: test.id

    saved_outcomes =
      for id <- ids, result = saved[to_string(id)], do: result.outcome

    draft_outcomes = for id <- ids, result = results[id], do: result.outcome

    "Saved: #{tally(saved_outcomes)} · Draft: #{tally(draft_outcomes)}"
  end

  defp summary_line(_tests, _saved, _results), do: nil

  defp tally([]), do: "not run"

  defp tally(outcomes) do
    failing = Enum.count(outcomes, &(&1 not in [:passed, :disabled]))
    passing = Enum.count(outcomes, &(&1 == :passed))

    cond do
      failing > 0 -> "#{failing} failing"
      passing > 0 -> "#{passing} passing"
      true -> "pipeline disabled"
    end
  end

  defp format_time(%NaiveDateTime{} = at, timezone),
    do: format_time(DateTime.from_naive!(at, "Etc/UTC"), timezone)

  defp format_time(at, timezone), do: FormatHelpers.format_timestamp(at, timezone, "")

  @doc """
  What a run's result says beyond its pill: a failure's table of the
  expectations that did not hold (type and why, with the expected and
  actual values folded under the why), the
  sentence `describe/1` gives for any other outcome but a pass. The values
  are recorded traffic, shown as the mask token when `masked`: each
  value whole as its token (`AlterneraProxy.MaskToken`) given `tenant_id`,
  so that a masked viewer still tells a value that changed from one that
  did not and from none, else as `**********`. The
  pipeline test editor (`Workbench.PipelineTestEditorItem`) adds a cell of
  its own to each failing row (`failure_actions`, given the failure).
  """
  attr :dom_id, :string, required: true
  attr :result, :map, required: true
  attr :masked, :boolean, default: true
  attr :tenant_id, :string, default: nil, doc: "for a masked value's token"

  attr :test, :map,
    default: nil,
    doc:
      "the test that failed (its `input`, `stubs`, `expectations`): for a viewer who sees values, each value the tenant's lists hide in it is shown as its token"

  slot :failure_actions, doc: "a last cell per failing row, given the failure (`:let`)"

  def result_detail(%{result: %{outcome: :failed}} = assigns) do
    assigns = assign(assigns, :failures, shown_failures(assigns))

    ~H"""
    <table id={"#{@dom_id}-failures"} class="alternera-table alternera-table-compact text-xs mt-2">
      <thead>
        <tr>
          <th>Expectation</th>
          <th>Why</th>
          <th :if={@failure_actions != []}><span class="sr-only">Actions</span></th>
        </tr>
      </thead>
      <tbody>
        <tr
          :for={{failure, index} <- Enum.with_index(@failures)}
          id={"#{@dom_id}-failure-#{index}"}
        >
          <td>{humanize(failure[:type])}</td>
          <td class="min-w-0">
            <p
              id={"#{@dom_id}-failure-#{index}-why"}
              class={[
                "font-medium",
                !@masked && "text-orange-700 dark:text-orange-300"
              ]}
            >
              {if @masked,
                do: "The values are recorded traffic, masked for you.",
                else: failure[:reason] && to_string(failure[:reason])}
              <span
                :if={not @masked and failure[:paths] not in [nil, []]}
                class="block font-normal"
              >
                Differs at <span class="font-mono">{Enum.join(failure[:paths], ", ")}</span>
              </span>
            </p>
            <details
              id={"#{@dom_id}-failure-#{index}-values"}
              phx-mounted={JS.ignore_attributes(["open"])}
              class="mt-1"
            >
              <summary class="cursor-pointer select-none text-gray-500 dark:text-gray-300">
                Expected and actual
              </summary>
              <div class="mt-1 space-y-2">
                <.failure_value
                  id={"#{@dom_id}-failure-#{index}-expected"}
                  label="Expected"
                  value={failure[:expected]}
                  masked={@masked}
                  tenant_id={@tenant_id}
                />
                <.failure_value
                  id={"#{@dom_id}-failure-#{index}-actual"}
                  label="Actual"
                  value={failure[:actual]}
                  masked={@masked}
                  tenant_id={@tenant_id}
                />
              </div>
            </details>
          </td>
          <td :if={@failure_actions != []}>
            {render_slot(@failure_actions, failure)}
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  def result_detail(%{result: %{outcome: :passed}} = assigns), do: ~H""

  def result_detail(assigns) do
    ~H"""
    <p id={"#{@dom_id}-detail"} class="mt-2 text-xs text-gray-700 dark:text-gray-300">
      {describe(@result)}
    </p>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :masked, :boolean, required: true
  attr :tenant_id, :string, default: nil

  # An expected or actual value: JSON or XML whole in the body viewer, with
  # its formatting and copy button; anything else a line cut for the table.
  defp failure_value(%{masked: false} = assigns) do
    text = payload_text(assigns.value)

    assigns =
      assign(assigns,
        text: text,
        content_type: text && BeforeAfterComponents.structured_content_type(text)
      )

    ~H"""
    <BeforeAfterComponents.body_pane
      :if={@content_type}
      id={@id}
      side={:response}
      caption={@label}
      body={@text}
      content_type={@content_type}
    />
    <.alternera_detail_list :if={!@content_type} layout="inline" size="xs" label_width="w-16">
      <:item label={@label} class="min-w-0 font-mono break-all">{shown(@value)}</:item>
    </.alternera_detail_list>
    """
  end

  defp failure_value(assigns) do
    ~H"""
    <.alternera_detail_list layout="inline" size="xs" label_width="w-16">
      <:item label={@label} class="min-w-0 font-mono break-all">
        {masked_value(@value, @tenant_id)}
      </:item>
    </.alternera_detail_list>
    """
  end

  # The failures as shown. A viewer who sees values (`masked` false) still
  # sees each value the tenant's lists hide as its token, as the API shows
  # it (`PipelineTestApi.hide_failure/2`): the reason, the expected and the
  # actual value, both sides of an assertion on a masked header. The stubs
  # are not read here: a test without them hides what its input and
  # expectations hold.
  defp shown_failures(%{result: result, masked: false, test: %{} = test, tenant_id: tenant_id})
       when is_binary(tenant_id) do
    test = if is_list(Map.get(test, :stubs)), do: test, else: Map.put(test, :stubs, [])
    hiding = PipelineTestApi.failure_hiding(test, tenant_id)

    for failure <- List.wrap(result.detail[:failed]) do
      hidden = PipelineTestApi.hide_failure(failure, hiding)
      Map.merge(failure, Map.take(hidden, [:reason, :expected, :actual]))
    end
  end

  defp shown_failures(%{result: result}), do: List.wrap(result.detail[:failed])

  # A masked value whole as its token, which says whether two values are
  # the same one; nothing seen reads as such.
  defp masked_value(nil, _tenant_id), do: "(none)"
  defp masked_value(_value, nil), do: DataMasker.mask_value()

  defp masked_value(value, tenant_id),
    do: MaskToken.token(tenant_id, payload_text(value) || to_string(value))

  defp payload_text(value) when is_binary(value), do: value

  defp payload_text(value) when is_map(value) or is_list(value) do
    case Jason.encode(value) do
      {:ok, text} -> text
      {:error, _reason} -> nil
    end
  end

  defp payload_text(_value), do: nil

  # ── wording ────────────────────────────────────────────────────────────

  @doc "The words of an outcome, as the pill says it."
  def outcome_label(nil), do: "Not run"
  def outcome_label(:passed), do: "Passed"
  def outcome_label(:failed), do: "Failed"
  def outcome_label(:stopped_matching), do: "Stopped matching"
  def outcome_label(:answered_by_another), do: "Answered by another pipeline"
  def outcome_label(:disabled), do: "Pipeline disabled"
  def outcome_label(:error), do: "Error"

  @doc """
  The pill colour of an outcome, here and on the Pipelines page
  (`TestStatus`). Stopped matching and answered by another are failures
  (spec scenarios 5 and 6); a disabled pipeline is neither (P5).
  """
  def outcome_pill(outcome) when outcome in [:stopped_matching, :answered_by_another],
    do: StatusColours.status_pill(:failed)

  def outcome_pill(nil), do: "alternera-pill-gray"
  def outcome_pill(outcome), do: StatusColours.status_pill(outcome)

  @doc "What a result that is neither a pass nor a list of failures says."
  def describe(%{outcome: :stopped_matching, detail: detail}) do
    case condition_text(detail[:condition]) do
      nil -> "The request no longer matches this pipeline."
      text -> "The request no longer matches this pipeline: #{text}."
    end
  end

  def describe(%{outcome: :answered_by_another, detail: detail}) do
    name = detail[:pipeline_name] || detail[:pipeline_id] || "Another pipeline"
    step = if detail[:step_id], do: " (step #{detail[:step_id]})", else: ""
    "Pipeline #{name}#{step} answered the request before this one ran."
  end

  def describe(%{outcome: :disabled}), do: "The pipeline is disabled, so the test did not run."

  def describe(%{outcome: :error, detail: detail}),
    do: "The test could not run: #{error_text(detail)}."

  def describe(%{outcome: outcome}), do: outcome_label(outcome)

  defp condition_text(%{kind: "private"}),
    do: "it is private: it matches no request and runs only when another pipeline calls it"

  defp condition_text(%{kind: "host", host_pattern: pattern}),
    do: "its host pattern #{pattern} does not match"

  defp condition_text(%{"type" => type} = condition),
    do: "the #{humanize(type)} condition#{value_text(condition["value"])} does not hold"

  defp condition_text(%{kind: kind} = condition),
    do: "the #{humanize(kind)} condition #{condition[:id]} does not hold"

  defp condition_text(_none), do: nil

  defp value_text(value) when is_binary(value) and value != "", do: " (#{value})"
  defp value_text(_value), do: ""

  defp error_text(%{reason: :no_stub_for_upstream}),
    do: "the request reaches the upstream, and the test has no recorded answer from it"

  defp error_text(%{reason: :no_stub_for_call} = detail) do
    ordinal = if detail[:ordinal], do: " (call #{detail[:ordinal]})", else: ""
    "step #{detail[:step_id]} made a call#{ordinal} the test has no recorded answer for"
  end

  defp error_text(%{reason: :unresolved_reference, name: name}),
    do: "#{name} could not be resolved"

  defp error_text(%{reason: :timeout, limit_ms: limit}),
    do: "the run took longer than #{limit} ms"

  defp error_text(%{reason: :crash, message: message}), do: message
  defp error_text(detail), do: inspect(detail)

  defp humanize(nil), do: ""
  defp humanize(value), do: value |> to_string() |> String.replace("_", " ")

  defp shown(:missing), do: "missing"
  defp shown(nil), do: "none"
  defp shown(value) when is_binary(value), do: String.slice(value, 0, 300)
  defp shown(value), do: inspect(value, limit: 20, printable_limit: 300)

  defp input_method(test), do: test.input["method"] || test.input[:method]

  defp input_path(test) do
    case test.input["url"] || test.input[:url] do
      # The path alone: the query may hold a value the viewer sees masked
      # elsewhere.
      url when is_binary(url) ->
        URI.parse(url).path || "/"

      _none ->
        ""
    end
  end

  defp redacted_headers(test) do
    for %{"name" => name} <- List.wrap(test.redaction_flags), do: name
  end
end
