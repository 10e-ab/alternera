defmodule AlterneraWeb.PipelinesLive.TestReview do
  @moduledoc """
  The failure review of pipeline tests (spec 067 S5, FR-035): the failing
  tests of a scope, one by one, in a modal (`#pipeline-test-review`).

  The Pipelines page renders this component once and opens it with
  `open/2` from three places: its **Review failures** button (scope
  `:all`), a tree node's **Review failures** action (`{:labels, pairs}`)
  and the editor's Tests panel (`{:pipeline, id}`, sent to the page as
  `{:pipeline_test_review, scope}`). The Workbench (`WorkbenchLive`)
  renders one of its own, `workbench_component_id/0`, which a flow tab's
  Review buttons open over the frame; each function below takes the id of
  the copy it is for.

  The queue is `PipelineTests.failing_now/3`: the scope's enabled tests are
  run and stored, and those whose latest stored run failed are reviewed.
  Closing tells the page (`{:pipeline_test_review_closed}`), which goes back
  to the flow the review came from. Each item opens with a fresh run on the saved
  pipelines (`PipelineTests.run/2`, off the LiveView process with
  `start_async/3`): a stored result is JSON and cannot be accepted, and the
  fresh one is what the verdicts take. The failing expectations show as the
  Tests page's Review Changes does, a page per step and the response's last
  (`pages/1`, **Next** and **Previous** going through them before the queue):
  **Headers Changed**, **Body Changed** and whatever else failed, each with the diff of expected against actual (none
  for a viewer who sees recorded values masked, as the Tests panel does) and
  the options `PipelineTests.ignorable/2` offers: a header in this test, a
  body path in this test or in every test of the tenant.
  **Accept** on a row and **Accept all headers** or **Accept body** take
  the run's value for those rows alone
  (`Testing.Review.accept_pipeline_failures/4`); **Accept all
  changes** makes the run's result the expectations. The verdicts (`Testing.Review.accept_pipeline_result/3`,
  `ignore_pipeline_field/4`) write with the `updated_at` of the test on
  screen; a test somebody changed in between is refused (`{:stale, by}`),
  said, read again and run again. After a verdict the item runs again and
  shows what it does now ("Passes now"); **Next** goes on, and past the
  last item the modal says "All failures handled", or how many of the
  queue's tests still fail (`outcomes`, each item's latest run here; an
  item never opened counts as not handled) with **Previous** to go back.

  While the modal is open the page is a participant of the tenant's shared
  review session (`Review.Session`, item `"pipeline_failure:<test id>"`),
  as the Tests page's failure review is: who is in the review shows in the
  title, Next and Previous step over items somebody else is on, and a
  chip's click opens that person's item. A review that cannot join (the
  licence's cap, no session) goes on alone, logged. The session monitors
  the page's process, so a closed tab leaves it; closing the modal leaves
  it at once.

  The page forwards `{:review, tenant_id, message}` (the session's) and
  `{:review_decided, event}` (`"tenant:<id>:tests"`, subscribed while the
  modal is open) here with `send_update/3`. Only a member who may write
  tests (`TestWriteAccess`) may open the review or decide.

  **Review updates** (spec 067 S7, FR-045) is the second mode
  (`open_updates/1`, the same three entry points): the pending staleness
  findings on the stubs of the scope's tests (`PipelineTests.pending_updates/2`),
  one by one, each shown by `TestReviewUpdate` (the review-session item is
  `"candidate:<id>"`). Nothing runs on opening an item. **Update the saved
  answer** (`Review.update_stub_answer/2`) writes the stub and reruns the
  owner's tests, so a test whose result changed shows in Review failures;
  **Ignore this field** (`Review.ignore_stub_change/4`) writes the test's or
  the tenant's rule and sweeps what it covers; **Dismiss**
  (`Review.dismiss_candidate/3`). A settled item drops out of the queue and
  the next pending one opens; past the last the modal says "All updates
  handled". After each verdict the page is told
  (`{:pipeline_test_updates_changed}`) so its badges are read again.
  """

  use AlterneraWeb, :live_component

  require Logger

  alias Alternera.Editing.SessionWatch
  alias Alternera.MaskingAccess
  alias Alternera.MaskToken
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.TestRun.Compare
  alias Alternera.Review.Session, as: ReviewSession
  alias Alternera.Review.Sessions, as: ReviewSessions
  alias Alternera.Testing.AssertionSuggestions, as: Suggestions
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestApi
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.Review
  alias AlterneraWeb.Components.AssertionDiff
  alias AlterneraWeb.DiffHelper
  alias AlterneraWeb.NotificationHelpers
  alias AlterneraWeb.PipelinesLive.EditingPresence
  alias AlterneraWeb.PipelinesLive.FlowGraph
  alias AlterneraWeb.PipelinesLive.TestReviewUpdate
  alias AlterneraWeb.PipelinesLive.TestsPanel
  alias AlterneraWeb.TestWriteAccess

  @component_id "pipeline-test-review-component"

  @doc """
  The id the Pipelines page renders this component under. The Workbench
  renders its own (`WorkbenchLive`, `workbench_component_id/0`), opened
  from a flow tab's Review buttons, and passes that id to the calls below.
  """
  def component_id, do: @component_id

  @doc "The id the Workbench renders this component under."
  def workbench_component_id, do: "workbench-test-review-component"

  @doc "Opens the review of `scope`'s failing tests (from the host's process)."
  def open(scope, id \\ @component_id), do: send_update(__MODULE__, id: id, open: scope)

  @doc "Opens the review of `scope`'s staleness updates (from the host's process)."
  def open_updates(scope, id \\ @component_id),
    do: send_update(__MODULE__, id: id, open_updates: scope)

  @doc "Forwards a review session message (`{:review, tenant_id, message}`)."
  def review_message(message, id \\ @component_id),
    do: send_update(__MODULE__, id: id, review_message: message)

  @doc "Forwards a verdict somebody made (`{:review_decided, event}`)."
  def review_decided(event, id \\ @component_id),
    do: send_update(__MODULE__, id: id, review_decided: event)

  # ── update ─────────────────────────────────────────────────────────────

  @impl true
  def update(%{open: scope}, socket), do: {:ok, start(socket, scope, :failures)}
  def update(%{open_updates: scope}, socket), do: {:ok, start(socket, scope, :updates)}

  def update(%{review_message: message}, socket),
    do: {:ok, handle_review_message(socket, message)}

  def update(%{review_decided: event}, socket),
    do: {:ok, handle_review_decided(socket, event)}

  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(Map.take(assigns, [:id, :tenant_id, :current_user]))
     |> assign_new(:open?, fn -> false end)
     |> assign_new(:mode, fn -> :failures end)
     |> assign_new(:update_exchange, fn -> nil end)
     |> assign_new(:update_options, fn -> [] end)
     |> assign_new(:complete?, fn -> false end)
     |> assign_new(:outcomes, fn -> %{} end)
     |> assign_new(:scope, fn -> nil end)
     |> assign_new(:queue, fn -> [] end)
     |> assign_new(:index, fn -> 0 end)
     |> assign_new(:names, fn -> %{} end)
     |> assign_new(:result, fn -> nil end)
     |> assign_new(:failures, fn -> [] end)
     |> assign_new(:page_index, fn -> 0 end)
     |> assign_new(:handling, fn -> nil end)
     |> assign_new(:run_generation, fn -> 0 end)
     |> assign_new(:running?, fn -> false end)
     |> assign_new(:deciding?, fn -> false end)
     # The verdict button clicked, spinning while it is decided (`deciding?`).
     |> assign_new(:pending, fn -> nil end)
     |> assign_new(:masked, fn -> true end)
     |> assign_new(:tenant_wide?, fn -> false end)
     |> assign_new(:subscribed?, fn -> false end)
     |> assign_review_defaults()}
  end

  defp assign_review_defaults(socket) do
    socket
    |> assign_new(:review_session, fn -> nil end)
    |> assign_new(:review_participant_id, fn -> nil end)
    |> assign_new(:review_participants, fn -> [] end)
    |> assign_new(:review_focus, fn -> nil end)
    |> assign_new(:review_join_tried?, fn -> false end)
  end

  # ── opening ────────────────────────────────────────────────────────────

  defp start(socket, scope, mode) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case access(socket, "open", mode) do
      :granted ->
        case queue(mode, scope, user, tenant_id) do
          [] ->
            send(self(), {:pipeline_test_review_closed})
            NotificationHelpers.notify_info(socket, nothing_text(mode))

          tests ->
            socket
            |> assign(
              open?: true,
              mode: mode,
              complete?: false,
              outcomes: %{},
              scope: scope,
              queue: tests,
              index: 0,
              names: pipeline_names(tenant_id),
              masked: MaskingAccess.scope(user, tenant_id) != :unmasked,
              tenant_wide?: Review.may_ignore_tenant_wide?(user, tenant_id)
            )
            |> subscribe()
            |> join_review_session()
            |> then(fn socket ->
              items = Enum.map(tests, &item/1)
              {claimed, socket} = claim_first(socket, items)
              assign(socket, :index, Enum.find_index(items, &(&1 == claimed)) || 0)
            end)
            |> open_current()
        end

      {:refused, message} ->
        # Never opened: the host learns it as a close (the Workbench gives
        # its frame back Escape and its close button).
        send(self(), {:pipeline_test_review_closed})
        NotificationHelpers.notify_error(socket, message)
    end
  end

  defp queue(:failures, scope, user, tenant_id),
    do: PipelineTests.failing_now(scope, tenant_id, actor: user)

  defp queue(:updates, scope, _user, tenant_id),
    do: PipelineTests.pending_updates(scope, tenant_id)

  defp nothing_text(:failures), do: "No failures to review"
  defp nothing_text(:updates), do: "No updates to review"

  defp pipeline_names(tenant_id) do
    for pipeline <- PipelineTests.tenant_pipelines(tenant_id),
        into: %{},
        do: {to_string(pipeline.id), pipeline[:name]}
  end

  defp open_current(socket) do
    socket = assign(socket, page_index: 0, failures: [], handling: nil)

    case current(socket.assigns) do
      nil ->
        assign(socket,
          complete?: true,
          result: nil,
          failures: [],
          running?: false,
          update_exchange: nil,
          update_options: []
        )

      %{candidate: _candidate} = entry ->
        %{current_user: user, tenant_id: tenant_id} = socket.assigns
        %{exchange: exchange, options: options} = TestReviewUpdate.load(entry, user, tenant_id)

        socket
        |> assign(complete?: false, update_exchange: exchange, update_options: options)
        |> sync_review_focus()

      test ->
        socket
        |> assign(complete?: false)
        |> sync_review_focus()
        |> run_current(test)
    end
  end

  # A fresh run of `test` on the saved pipelines; a result of an older run
  # (another item, an earlier verdict) is dropped by its generation.
  defp run_current(socket, test) do
    tenant_id = socket.assigns.tenant_id
    generation = socket.assigns.run_generation + 1

    socket
    |> assign(run_generation: generation, running?: true, result: nil)
    |> start_async(:review_run, fn ->
      {generation, test.id, PipelineTests.run(test, tenant_id)}
    end)
  end

  @impl true
  def handle_async(:review_run, {:ok, {generation, test_id, result}}, socket) do
    current = current(socket.assigns)

    if (generation == socket.assigns.run_generation and current) && current.id == test_id do
      failures =
        socket.assigns.failures
        |> settled(failures(current, result, socket.assigns), result, socket.assigns.handling)

      {:noreply,
       assign(socket,
         running?: false,
         result: result,
         outcomes: Map.put(socket.assigns.outcomes, item(current), result.outcome),
         failures: failures,
         handling: nil,
         page_index: min(socket.assigns.page_index, max(length(pages(failures)) - 1, 0))
       )}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:review_run, {:exit, reason}, socket) do
    Logger.error("[PipelinesLive.TestReview] The review's test run crashed: #{inspect(reason)}")

    {:noreply,
     assign(socket,
       running?: false,
       result: %{outcome: :error, detail: %{reason: :crash, message: "The run crashed"}},
       failures: []
     )}
  end

  def handle_async(:review_verdict, {:ok, {test_id, what, outcome}}, socket) do
    handling = if match?({:ok, _test}, outcome), do: socket.assigns.handling
    socket = assign(socket, deciding?: false, pending: nil, handling: handling)

    case outcome do
      {:ok, _test} ->
        {:noreply,
         socket
         |> NotificationHelpers.notify_success(what)
         |> reload_and_rerun(test_id)}

      {:error, {:stale, by}} ->
        # Logged by `Testing.Review` with the test's id.
        {:noreply,
         socket
         |> NotificationHelpers.notify_error(
           "#{by} changed this test after you opened it; it was read and run again"
         )
         |> reload_and_rerun(test_id)}

      {:error, :pipeline_changed} ->
        # Logged by `Testing.Review` with both versions.
        {:noreply,
         socket
         |> NotificationHelpers.notify_error(
           "The pipeline was saved after this run, so its result was not accepted; " <>
             "it ran again on the saved pipeline"
         )
         |> reload_and_rerun(test_id)}

      {:error, :tenant_admin_only} ->
        {:noreply,
         NotificationHelpers.notify_error(
           socket,
           "Only a tenant admin can ignore a field in every test"
         )}

      {:error, :settings_not_refreshed} ->
        {:noreply,
         NotificationHelpers.notify_error(
           socket,
           "The field is ignored in every test, but the settings did not reload yet: " <>
             "run the tests again in a moment"
         )}

      {:error, error} ->
        Logger.error(
          "[PipelinesLive.TestReview] Verdict on pipeline test #{test_id} failed: #{inspect(error)}"
        )

        {:noreply, NotificationHelpers.notify_error(socket, "The test could not be changed")}
    end
  end

  def handle_async(:review_verdict, {:exit, reason}, socket) do
    Logger.error("[PipelinesLive.TestReview] A review verdict crashed: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(deciding?: false, pending: nil)
     |> NotificationHelpers.notify_error("The test could not be changed")}
  end

  def handle_async(:review_update_verdict, {:ok, {candidate_id, what, outcome}}, socket) do
    socket = assign(socket, deciding?: false, pending: nil)

    case outcome do
      {:ok, _settled} ->
        send(self(), {:pipeline_test_updates_changed})

        {:noreply,
         socket
         |> NotificationHelpers.notify_success(what)
         |> refresh_updates(candidate_id)}

      {:error, {:already_settled, _candidate}} ->
        # Logged by `Testing.Review` with the candidate's id.
        {:noreply,
         socket
         |> NotificationHelpers.notify_info("Somebody already handled this update")
         |> refresh_updates(candidate_id)}

      {:error, {:not_allowed, message}} ->
        Logger.warning(
          "[PipelinesLive.TestReview] Update #{candidate_id} refused: #{inspect(message)}"
        )

        {:noreply, NotificationHelpers.notify_error(socket, message)}

      {:error, :not_licensed} ->
        Logger.warning("[PipelinesLive.TestReview] Update #{candidate_id}: not licensed")

        {:noreply,
         NotificationHelpers.notify_error(socket, "Staleness updates need the licence for them")}

      {:error, :tenant_admin_only} ->
        {:noreply,
         NotificationHelpers.notify_error(
           socket,
           "Only a tenant admin can ignore a field in every test"
         )}

      {:error, :settings_not_refreshed} ->
        {:noreply,
         NotificationHelpers.notify_error(
           socket,
           "The field is ignored in every test, but the settings did not reload yet"
         )}

      {:error, error} ->
        Logger.error(
          "[PipelinesLive.TestReview] Verdict on update #{candidate_id} failed: #{inspect(error)}"
        )

        {:noreply, NotificationHelpers.notify_error(socket, "The update could not be handled")}
    end
  end

  def handle_async(:review_update_verdict, {:exit, reason}, socket) do
    Logger.error("[PipelinesLive.TestReview] An update verdict crashed: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(deciding?: false, pending: nil)
     |> NotificationHelpers.notify_error("The update could not be handled")}
  end

  # The pending updates read again after `candidate_id` was settled: the
  # next pending item after it opens, else the first one left, else the
  # review is done.
  defp refresh_updates(socket, candidate_id) do
    %{queue: old, index: index, scope: scope, tenant_id: tenant_id} = socket.assigns
    fresh = PipelineTests.pending_updates(scope, tenant_id)
    fresh_ids = Enum.map(fresh, &item/1)

    later =
      old
      |> Enum.drop(index)
      |> Enum.map(&item/1)
      |> Enum.reject(&(&1 == "candidate:#{candidate_id}"))
      |> Enum.find(&(&1 in fresh_ids))

    slot = (later && Enum.find_index(fresh_ids, &(&1 == later))) || 0

    socket
    |> assign(queue: fresh, index: slot)
    |> open_current()
  end

  # The test as stored now, in its slot, run again when it is on screen.
  defp reload_and_rerun(socket, test_id) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case Ash.get(PipelineTest, test_id,
           action: :any,
           load: :stubs,
           actor: user,
           tenant: tenant_id
         ) do
      {:ok, test} ->
        socket = update(socket, :queue, &replace_test(&1, test))

        case current(socket.assigns) do
          %{id: ^test_id} = shown -> run_current(socket, shown)
          _other -> socket
        end

      {:error, error} ->
        Logger.error(
          "[PipelinesLive.TestReview] Could not read pipeline test #{test_id} again: " <>
            inspect(error)
        )

        NotificationHelpers.notify_error(socket, "The test could not be read again")
    end
  end

  defp replace_test(queue, test),
    do: Enum.map(queue, &if(&1.id == test.id, do: test, else: &1))

  # Each failing expectation with what Ignore this field offers for it,
  # numbered across the item (`pipeline-test-review-ignore-<n>-…`). A spy's
  # row holds no recorded value: `spy` is its diff, from this run, for one
  # who may see it.
  defp failures(test, %{outcome: :failed} = result, assigns) do
    known =
      Suggestions.data(%{
        run: result[:observed],
        masked: assigns.masked,
        shown: &Suggestions.redacted(&1, assigns.tenant_id)
      })

    expectations = Compare.all_assertions(test.expectations)
    hiding = hiding(test, assigns)

    {rows, _next} =
      result.detail
      |> Map.get(:failed)
      |> List.wrap()
      |> Enum.map_reduce(0, fn failure, n ->
        spy = spy_mismatch(test, failure, known)
        fields = PipelineTests.ignorable(test, failure) ++ spy_fields(failure, spy)
        options = Enum.with_index(fields, n)
        acceptable? = Compare.retake_row(test.expectations, failure[:id], observed(result)) != nil

        row = %{
          failure: hidden_failure(failure, hiding),
          spy: hidden_spy(spy, hiding),
          options: options,
          acceptable?: acceptable?,
          name: header_name(test, failure[:id]),
          assertion: Enum.find(expectations, &(&1["id"] == failure[:id]))
        }

        {row, n + length(fields)}
      end)

    with_steps(rows, assigns.tenant_id)
  end

  defp failures(_test, _result, _assigns), do: []

  # As the Tests page's sections do, what a verdict settled stays on screen,
  # muted: a row the run no longer fails keeps its place, marked with how.
  defp settled(rows, fresh, %{outcome: outcome}, handling) when outcome in [:passed, :failed] do
    by_id = Map.new(fresh, &{&1.failure[:id], &1})

    kept =
      Enum.map(rows, fn row ->
        by_id[row.failure[:id]] || Map.put_new(done(row), :handled, handling || :passing)
      end)

    shown = MapSet.new(rows, & &1.failure[:id])
    kept ++ Enum.reject(fresh, &MapSet.member?(shown, &1.failure[:id]))
  end

  defp settled(_rows, fresh, _result, _handling), do: fresh

  defp done(row), do: %{row | options: [], acceptable?: false}

  defp observed(result), do: result[:observed] || %{}

  # Every row with the step it looks at, named as the Pipelines page names one
  # (`transform-1 · Transform`).
  defp with_steps(rows, tenant_id) do
    names =
      rows
      |> Enum.map(&(&1.assertion || %{})["pipeline_id"])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Map.new(&{&1, flow_of(&1, tenant_id)})

    Enum.map(rows, &Map.put(&1, :step, step_of(&1.assertion, names)))
  end

  defp flow_of(pipeline_id, tenant_id) do
    case Ash.get(Pipeline, pipeline_id, tenant: tenant_id, authorize?: false) do
      {:ok, pipeline} ->
        FlowGraph.build(pipeline)

      {:error, error} ->
        Logger.warning(
          "[PipelinesLive.TestReview] Could not name the steps of #{pipeline_id}: #{inspect(error)}"
        )

        nil
    end
  end

  defp step_of(%{"upstream" => true, "pipeline_id" => id}, _names),
    do: %{key: {id, :upstream}, label: "Upstream"}

  # A step the saved pipeline no longer has (`gone?`) is named by its id
  # alone, and its rows say so (`reason_text/1`).
  defp step_of(%{"step_id" => step_id, "pipeline_id" => id}, names) when is_binary(step_id) do
    flow = names[id]

    case flow && FlowGraph.find_by_id(flow, step_id) do
      %{name: name} -> %{key: {id, step_id}, label: "#{step_id} · #{name}", gone?: false}
      nil when is_map(flow) -> %{key: {id, step_id}, label: step_id, gone?: true}
      _unknown -> %{key: {id, step_id}, label: step_id, gone?: false}
    end
  end

  defp step_of(_assertion, _names), do: nil

  # One page per step, the response's expectations together on the last.
  defp pages(failures) do
    {steps, response} = Enum.split_with(failures, & &1.step)

    pages =
      steps
      |> Enum.group_by(& &1.step.key)
      |> Map.values()
      |> Enum.sort_by(fn [row | _] -> Enum.find_index(steps, &(&1 == row)) end)
      |> Enum.map(fn [row | _] = rows -> %{title: row.step.label, rows: rows} end)

    if response == [], do: pages, else: pages ++ [%{title: "Response", rows: response}]
  end

  defp header_name(test, id) do
    test.expectations
    |> Compare.all_assertions()
    |> Enum.find_value(&(&1["id"] == id && &1["header_name"]))
  end

  defp spy_mismatch(test, failure, known) do
    test.expectations
    |> Compare.step_assertions()
    |> Enum.find(&(&1["id"] == failure[:id] and &1["type"] in ["step_input", "step_output"]))
    |> case do
      nil -> nil
      row -> Suggestions.spy_mismatch(row, known)
    end
  end

  defp spy_fields(_failure, nil), do: []

  defp spy_fields(failure, %{paths: paths}),
    do: Enum.map(paths, &{:spy_body, failure[:id], &1})

  # ── events ─────────────────────────────────────────────────────────────

  @impl true
  def handle_event("review_close", _params, socket), do: {:noreply, close(socket)}

  def handle_event("review_next", _params, socket), do: {:noreply, step(socket, 1)}
  def handle_event("review_previous", _params, socket), do: {:noreply, step(socket, -1)}

  def handle_event("review_jump", %{"item" => "pipeline_failure:" <> test_id}, socket) do
    case Enum.find_index(socket.assigns.queue, &(to_string(&1.id) == test_id)) do
      nil -> {:noreply, socket}
      slot -> {:noreply, socket |> assign(:index, slot) |> open_current()}
    end
  end

  def handle_event("review_jump", %{"item" => "candidate:" <> candidate_id}, socket) do
    case Enum.find_index(socket.assigns.queue, &(item(&1) == "candidate:#{candidate_id}")) do
      nil -> {:noreply, socket}
      slot -> {:noreply, socket |> assign(:index, slot) |> open_current()}
    end
  end

  def handle_event("review_jump", params, socket) do
    Logger.warning(
      "[PipelinesLive.TestReview] review_jump with an unknown item: #{inspect(params)}"
    )

    {:noreply, socket}
  end

  def handle_event("review_accept", _params, socket) do
    with {:ok, test, result} <- decidable(socket, "review_accept"),
         true <- is_map(result[:observed]) || {:refused, "This run has no result to accept"} do
      opts = verdict_opts(socket)

      {:noreply,
       decide(
         assign(socket, handling: :accepted, pending: nil),
         test,
         "Accepted the new result",
         fn ->
           Review.accept_pipeline_result(test, result, opts)
         end
       )}
    else
      {:refused, message} -> {:noreply, NotificationHelpers.notify_error(socket, message)}
    end
  end

  def handle_event("review_accept_rows", %{"ids" => ids}, socket) do
    ids = String.split(ids, ",", trim: true)

    with {:ok, test, result} <- decidable(socket, "review_accept_rows"),
         true <- acceptable?(socket, ids) || {:refused, "This change cannot be accepted alone"} do
      opts = verdict_opts(socket)
      socket = assign(socket, handling: :accepted, pending: "accept:" <> Enum.join(ids, ","))

      {:noreply,
       decide(socket, test, "Accepted the change", fn ->
         Review.accept_pipeline_failures(test, ids, result, opts)
       end)}
    else
      {:refused, message} -> {:noreply, NotificationHelpers.notify_error(socket, message)}
    end
  end

  def handle_event("review_ignore", %{"option" => option, "scope" => scope}, socket)
      when scope in ["test", "tenant"] do
    with {:ok, test, _result} <- decidable(socket, "review_ignore"),
         {:ok, field} <- option_field(socket, option),
         :ok <- ignorable_for(field, scope) do
      opts = verdict_opts(socket)
      socket = assign(socket, handling: :ignored, pending: "ignore:#{option}:#{scope}")
      scope = String.to_existing_atom(scope)

      {:noreply,
       decide(socket, test, ignored_text(field, scope), fn ->
         Review.ignore_pipeline_field(test, field, scope, opts)
       end)}
    else
      {:refused, message} -> {:noreply, NotificationHelpers.notify_error(socket, message)}
    end
  end

  def handle_event("review_ignore", params, socket) do
    Logger.warning("[PipelinesLive.TestReview] review_ignore with #{inspect(params)}")
    {:noreply, socket}
  end

  def handle_event("review_update_answer", _params, socket) do
    case update_decidable(socket, "review_update_answer") do
      {:ok, entry} ->
        opts = verdict_opts(socket)
        id = entry.candidate.id

        {:noreply,
         decide_update(socket, id, "Saved answer updated; the test ran again", fn ->
           Review.update_stub_answer(id, opts)
         end)}

      {:refused, message} ->
        {:noreply, NotificationHelpers.notify_error(socket, message)}
    end
  end

  def handle_event("review_update_ignore", %{"option" => option, "scope" => scope}, socket)
      when scope in ["test", "tenant"] do
    with {:ok, entry} <- update_decidable(socket, "review_update_ignore"),
         {:ok, field} <- update_option_field(socket, option),
         :ok <- ignorable_for(field, scope) do
      opts = verdict_opts(socket)
      scope = String.to_existing_atom(scope)
      id = entry.candidate.id

      {:noreply,
       decide_update(socket, id, ignored_text(field, scope), fn ->
         Review.ignore_stub_change(id, field, scope, opts)
       end)}
    else
      {:refused, message} -> {:noreply, NotificationHelpers.notify_error(socket, message)}
    end
  end

  def handle_event("review_update_ignore", params, socket) do
    Logger.warning("[PipelinesLive.TestReview] review_update_ignore with #{inspect(params)}")
    {:noreply, socket}
  end

  def handle_event("review_dismiss", _params, socket) do
    case update_decidable(socket, "review_dismiss") do
      {:ok, entry} ->
        opts = verdict_opts(socket)
        id = entry.candidate.id

        {:noreply,
         decide_update(socket, id, "Update dismissed", fn ->
           Review.dismiss_candidate(id, "Dismissed from the pipeline test review", opts)
         end)}

      {:refused, message} ->
        {:noreply, NotificationHelpers.notify_error(socket, message)}
    end
  end

  defp update_decidable(socket, event) do
    with :granted <- access(socket, event, :updates) do
      case current(socket.assigns) do
        _entry when socket.assigns.deciding? ->
          {:refused, "Wait for the last decision to finish"}

        %{candidate: _candidate} = entry ->
          {:ok, entry}

        _none ->
          Logger.warning("[PipelinesLive.TestReview] #{event} with no update on screen")
          {:refused, "There is no update on screen"}
      end
    end
  end

  defp update_option_field(socket, option) do
    case Enum.find_value(socket.assigns.update_options, fn {field, n} ->
           to_string(n) == option && field
         end) do
      nil ->
        Logger.warning(
          "[PipelinesLive.TestReview] review_update_ignore: no option #{inspect(option)}"
        )

        {:refused, "That field is no longer offered"}

      field ->
        {:ok, field}
    end
  end

  defp decide_update(socket, candidate_id, what, fun) do
    socket
    |> assign(:deciding?, true)
    |> start_async(:review_update_verdict, fn -> {candidate_id, what, fun.()} end)
  end

  defp decidable(socket, event) do
    with :granted <- access(socket, event, :failures) do
      case {current(socket.assigns), socket.assigns.result} do
        {_test, _result} when socket.assigns.deciding? or socket.assigns.running? ->
          {:refused, "Wait for the test to finish running"}

        {nil, _result} ->
          Logger.warning("[PipelinesLive.TestReview] #{event} with no item on screen")
          {:refused, "There is no test on screen"}

        {_test, nil} ->
          {:refused, "Wait for the test to finish running"}

        {test, result} ->
          {:ok, test, result}
      end
    end
  end

  defp option_field(socket, option) do
    found =
      Enum.find_value(socket.assigns.failures, fn %{options: options} ->
        Enum.find_value(options, fn {field, n} -> to_string(n) == option && field end)
      end)

    case found do
      nil ->
        Logger.warning("[PipelinesLive.TestReview] review_ignore: no option #{inspect(option)}")
        {:refused, "That field is no longer offered"}

      field ->
        {:ok, field}
    end
  end

  defp ignorable_for({:header, _type, _name}, "tenant"),
    do: {:refused, "A header can be ignored in this test only"}

  defp ignorable_for(_field, _scope), do: :ok

  # `origin:` names this view in the verdict's broadcast, so the event can be
  # told from one the same person made in another tab (`by` is a name).
  defp acceptable?(socket, ids) do
    offered = for %{acceptable?: true, failure: %{id: id}} <- socket.assigns.failures, do: id
    ids != [] and Enum.all?(ids, &(&1 in offered))
  end

  defp verdict_opts(socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    [actor: user, tenant: tenant_id, origin: origin(socket)]
  end

  # The review session's participant id; a view reviewing alone (no session)
  # has none and is named by its LiveView process instead.
  defp origin(socket), do: socket.assigns.review_participant_id || self()

  defp decide(socket, test, what, fun) do
    test_id = test.id

    socket
    |> assign(:deciding?, true)
    |> start_async(:review_verdict, fn -> {test_id, what, fun.()} end)
  end

  defp ignored_text({_kind, _type, field}, :test), do: "#{field} is ignored in this test"
  defp ignored_text({_kind, _type, field}, :tenant), do: "#{field} is ignored in every test"

  defp step(socket, direction) do
    page = socket.assigns.page_index + direction

    if page in 0..(length(pages(socket.assigns.failures)) - 1)//1,
      do: assign(socket, :page_index, page),
      else: step_test(socket, direction)
  end

  defp step_test(socket, direction) do
    %{queue: queue, index: index} = socket.assigns
    claimed = claimed_by_others(socket)

    candidates =
      if direction > 0,
        do: Enum.to_list((index + 1)..(length(queue) - 1)//1),
        else: Enum.to_list((index - 1)..0//-1)

    next =
      Enum.find(candidates, fn slot ->
        not MapSet.member?(claimed, item(Enum.at(queue, slot)))
      end) || index + direction

    if next < 0,
      do: socket,
      else: socket |> assign(:index, next) |> open_current()
  end

  defp close(socket) do
    send(self(), {:pipeline_test_review_closed})

    socket
    |> leave_review_session()
    |> unsubscribe()
    |> assign(
      open?: false,
      complete?: false,
      outcomes: %{},
      update_exchange: nil,
      update_options: [],
      queue: [],
      index: 0,
      result: nil,
      failures: [],
      running?: false,
      deciding?: false,
      pending: nil,
      run_generation: socket.assigns.run_generation + 1
    )
  end

  defp access(socket, event, mode) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        :granted

      access ->
        TestWriteAccess.log_refusal("PipelinesLive.TestReview #{event}", user, tenant_id, access)
        {:refused, TestWriteAccess.refusal_message(access, review_action(mode))}
    end
  end

  defp review_action(:failures), do: "review test failures"
  defp review_action(:updates), do: "review test updates"

  defp current(%{queue: queue, index: index}), do: Enum.at(queue, index)

  defp item(%{candidate: candidate}), do: "candidate:#{candidate.id}"
  defp item(test), do: "pipeline_failure:#{test.id}"

  # ── verdicts somebody else made ────────────────────────────────────────

  defp subscribe(%{assigns: %{subscribed?: true}} = socket), do: socket

  defp subscribe(socket) do
    if connected?(socket) do
      case Phoenix.PubSub.subscribe(Alternera.PubSub, tests_topic(socket)) do
        :ok ->
          assign(socket, :subscribed?, true)

        {:error, error} ->
          Logger.error(
            "[PipelinesLive.TestReview] Could not follow review verdicts: #{inspect(error)}"
          )

          socket
      end
    else
      socket
    end
  end

  defp unsubscribe(%{assigns: %{subscribed?: true}} = socket) do
    Phoenix.PubSub.unsubscribe(Alternera.PubSub, tests_topic(socket))
    assign(socket, :subscribed?, false)
  end

  defp unsubscribe(socket), do: socket

  defp tests_topic(socket), do: "tenant:#{socket.assigns.tenant_id}:tests"

  # Another view decided the item on screen (somebody else, or the same
  # person in another tab): it is read and run again. This view's own
  # verdicts, told by their `origin`, are rerun where they finish.
  defp handle_review_decided(%{assigns: %{open?: true}} = socket, %{item: item_key} = event) do
    shown = current(socket.assigns)

    cond do
      is_nil(shown) or item(shown) != item_key or Map.get(event, :origin) == origin(socket) ->
        socket

      socket.assigns.mode == :updates ->
        socket
        |> NotificationHelpers.notify_info("#{Map.get(event, :by)} decided on this update")
        |> refresh_updates(shown.candidate.id)

      true ->
        socket
        |> NotificationHelpers.notify_info("#{Map.get(event, :by)} decided on this test")
        |> reload_and_rerun(shown.id)
    end
  end

  defp handle_review_decided(socket, _event), do: socket

  # ── the shared review session ──────────────────────────────────────────

  defp join_review_session(%{assigns: %{review_join_tried?: true}} = socket), do: socket

  defp join_review_session(socket) do
    if connected?(socket),
      do: socket |> assign(:review_join_tried?, true) |> attempt_review_join(),
      else: socket
  end

  defp attempt_review_join(socket) do
    tenant_id = socket.assigns.tenant_id

    # A session that idles out as it is joined is opened again
    # (`Review.Sessions.open_and_join/4`).
    case ReviewSessions.open_and_join(tenant_id, socket.assigns.current_user, pid: self()) do
      {:ok, pid, participant_id, snapshot} ->
        SessionWatch.watch(pid, {:review, tenant_id})

        assign(socket,
          review_session: pid,
          review_participant_id: participant_id,
          review_participants: snapshot.participants
        )

      {:error, {:review_cap, names}} ->
        Logger.warning(
          "[PipelinesLive.TestReview] Review of tenant #{tenant_id}: not joined, " <>
            "#{Enum.join(names, ", ")} already reviewing without the collaborative editing " <>
            "licence; reviewing alone"
        )

        socket

      {:error, reason} ->
        Logger.warning(
          "[PipelinesLive.TestReview] Review of tenant #{tenant_id}: session not joined " <>
            "(#{inspect(reason)}); reviewing alone"
        )

        socket
    end
  catch
    :exit, reason ->
      Logger.error(
        "[PipelinesLive.TestReview] Review session of tenant #{socket.assigns.tenant_id} " <>
          "not reachable: #{inspect(reason)}; reviewing alone"
      )

      socket
  end

  defp leave_review_session(socket) do
    {_result, socket} = review_call(socket, "leave", &ReviewSession.leave/2)

    assign(socket,
      review_session: nil,
      review_participant_id: nil,
      review_participants: [],
      review_focus: nil,
      review_join_tried?: false
    )
  end

  defp sync_review_focus(socket) do
    item = socket.assigns |> current() |> then(&(&1 && item(&1)))

    if socket.assigns.review_participant_id && item != socket.assigns.review_focus do
      case review_call(socket, "focus", &ReviewSession.focus(&1, &2, item)) do
        {{:ok, :ok}, socket} ->
          assign(socket, :review_focus, item)

        {{:ok, {:error, reason}}, socket} ->
          Logger.warning(
            "[PipelinesLive.TestReview] Review session refused focus on #{inspect(item)}: " <>
              inspect(reason)
          )

          assign(socket, :review_focus, item)

        {_none_or_exit, socket} ->
          socket
      end
    else
      socket
    end
  end

  defp claim_first(socket, []), do: {nil, socket}

  defp claim_first(socket, items) do
    case review_call(socket, "claim_first", &ReviewSession.claim_first(&1, &2, items)) do
      {{:ok, {:ok, item}}, socket} ->
        {item, assign(socket, :review_focus, item)}

      {{:ok, {:error, reason}}, socket} ->
        Logger.warning(
          "[PipelinesLive.TestReview] Review session refused to claim one of " <>
            "#{length(items)} items: #{inspect(reason)}; picking from the local copy"
        )

        {first_unclaimed(socket, items), socket}

      {_none_or_exit, socket} ->
        {first_unclaimed(socket, items), socket}
    end
  end

  defp first_unclaimed(socket, items) do
    claimed = claimed_by_others(socket)
    Enum.find(items, hd(items), &(not MapSet.member?(claimed, &1)))
  end

  defp review_call(socket, what, fun) do
    case socket.assigns do
      %{review_session: pid, review_participant_id: participant_id}
      when is_pid(pid) and is_binary(participant_id) ->
        try do
          {{:ok, fun.(pid, participant_id)}, socket}
        catch
          :exit, reason ->
            Logger.error(
              "[PipelinesLive.TestReview] Review session #{what} failed: #{inspect(reason)}; " <>
                "reviewing alone"
            )

            {:exit,
             assign(socket,
               review_session: nil,
               review_participant_id: nil,
               review_participants: []
             )}
        end

      _ ->
        {:none, socket}
    end
  end

  defp claimed_by_others(socket) do
    me = socket.assigns.review_participant_id

    socket.assigns.review_participants
    |> Enum.reject(&(&1.id == me or is_nil(&1.focus)))
    |> MapSet.new(& &1.focus)
  end

  defp handle_review_message(%{assigns: %{review_participant_id: nil}} = socket, _message),
    do: socket

  # The session went down (`Editing.SessionWatch`): joined again, and the
  # item shown claimed again. One about a session already left is old news.
  defp handle_review_message(
         %{assigns: %{review_session: pid}} = socket,
         {:session_down, pid, reason}
       ) do
    Logger.warning(
      "[PipelinesLive.TestReview] Review session of tenant #{socket.assigns.tenant_id} " <>
        "went down (#{inspect(reason)}), joining again"
    )

    socket
    |> assign(
      review_session: nil,
      review_participant_id: nil,
      review_participants: [],
      review_focus: nil
    )
    |> attempt_review_join()
    |> sync_review_focus()
  end

  defp handle_review_message(socket, {:session_down, _pid, _reason}), do: socket

  defp handle_review_message(socket, {:presence, participants}),
    do: assign(socket, :review_participants, participants)

  # Agents' proposals are the Tests page's; this review has none to take.
  defp handle_review_message(socket, {:proposals, _proposals}), do: socket

  defp handle_review_message(socket, message) do
    Logger.warning(
      "[PipelinesLive.TestReview] Unexpected review session message: #{inspect(message)}"
    )

    socket
  end

  # Where each other participant is, for its chip (`EditingPresence.header/1`).
  defp review_places(assigns) do
    queue = Enum.map(assigns.queue, &item/1)
    shown = assigns |> current() |> then(&(&1 && item(&1)))
    total = length(queue)

    for participant <- assigns.review_participants,
        participant.id != assigns.review_participant_id,
        place = review_place(participant.focus, shown, queue, total),
        into: %{},
        do: {participant.id, place}
  end

  defp review_place(nil, _shown, _queue, _total), do: nil

  defp review_place(item, item, _queue, _total),
    do: %{label: "here", title: "On the item you are looking at", jump: nil}

  defp review_place(item, _shown, queue, total) do
    case Enum.find_index(queue, &(&1 == item)) do
      nil ->
        %{label: "elsewhere", title: "On an item outside your review", jump: nil}

      slot ->
        %{label: "#{slot + 1}", title: "On #{slot + 1} of #{total}: click to open it", jump: item}
    end
  end

  # ── render ─────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    entry = current(assigns)

    assigns =
      assign(assigns,
        entry: entry,
        test: if(assigns.mode == :updates, do: entry && entry.test, else: entry),
        places: if(assigns.open?, do: review_places(assigns), else: %{})
      )

    ~H"""
    <div id={@id}>
      <.alternera_modal
        :if={@open?}
        id="pipeline-test-review"
        title={if @mode == :updates, do: "Review update", else: "Review failure"}
        on_cancel="review_close"
        on_cancel_target={@myself}
        size="4xl"
      >
        <:title_extra>
          <div
            :if={@review_participants != []}
            id="pipeline-test-review-presence"
            class="flex min-w-0 items-center"
          >
            <EditingPresence.header
              id_prefix="pipeline-test-review-chips"
              participants={@review_participants}
              me={@review_participant_id}
              noun="review"
              places={@places}
              jump="review_jump"
              jump_target={@myself}
            />
          </div>
        </:title_extra>
        <:body>
          <.review_end
            :if={@complete?}
            mode={@mode}
            left={unhandled(@mode, @queue, @outcomes)}
            total={length(@queue)}
          />

          <div :if={@test && not @complete?} class="space-y-4">
            <div class={[
              "flex items-center justify-between gap-3 px-3 py-2 rounded-lg bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4",
              if(@mode == :updates, do: "border-l-amber-500", else: "border-l-orange-500")
            ]}>
              <div class="min-w-0 flex-1 text-xs text-gray-900 dark:text-gray-100">
                <div
                  :if={length(@queue) > 1}
                  id="pipeline-test-review-position"
                  class="font-semibold"
                >
                  {if @mode == :updates, do: "Update", else: "Test"} {@index + 1} of {length(@queue)}
                </div>
                <div
                  id="pipeline-test-review-name"
                  class="truncate text-gray-600 dark:text-gray-300"
                  title={@test.name}
                >
                  {@test.name}
                </div>
                <div
                  id="pipeline-test-review-pipeline"
                  class="truncate text-gray-500 dark:text-gray-400"
                >
                  Pipeline: {Map.get(@names, to_string(@test.pipeline_id)) || "(unknown pipeline)"}
                </div>
              </div>
            </div>

            <TestReviewUpdate.details
              :if={@mode == :updates}
              entry={@entry}
              exchange={@update_exchange}
              options={@update_options}
              masked={@masked}
              tenant_wide={@tenant_wide?}
              busy={@deciding?}
              timezone={(@current_user && @current_user.timezone) || "UTC"}
              target={@myself}
            />

            <div :if={@mode == :failures} class="flex flex-wrap items-center gap-2">
              <span class="text-xs text-gray-600 dark:text-gray-300">Run now, on the saved pipelines:</span>
              <span
                :if={@running?}
                id="pipeline-test-review-running"
                role="status"
                class="inline-flex items-center text-xs text-gray-500 dark:text-gray-300"
              >
                <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1 animate-spin" /> Running…
              </span>
              <span
                :if={@result}
                id="pipeline-test-review-outcome"
                data-outcome={@result.outcome}
                class={["alternera-pill", TestsPanel.outcome_pill(@result.outcome)]}
              >
                {TestsPanel.outcome_label(@result.outcome)}
              </span>
            </div>

            <.callout
              :if={@result && @result.outcome == :passed}
              id="pipeline-test-review-passes"
              kind={:success}
              size={:sm}
            >
              <:title>Passes now</:title>
              <p>This test passes on the saved pipelines. Go on with <strong>Next</strong>.</p>
            </.callout>

            <p
              :if={@result && @result.outcome not in [:passed, :failed]}
              id="pipeline-test-review-detail"
              class="text-xs text-gray-700 dark:text-gray-300"
            >
              {TestsPanel.describe(@result)}
            </p>

            <.failure_sections
              :if={@failures != []}
              failures={@failures}
              page_index={@page_index}
              masked={@masked}
              tenant_wide?={@tenant_wide?}
              disabled={@deciding? or @running?}
              pending={@deciding? && @pending}
              target={@myself}
            />
          </div>
        </:body>
        <:actions>
          <button
            :if={not @complete?}
            type="button"
            id="pipeline-test-review-next"
            phx-click="review_next"
            phx-target={@myself}
            disabled={@deciding?}
            class="alternera-btn alternera-btn-secondary"
          >
            Next <.icon name="hero-chevron-right" class="w-4 h-4 ml-1" />
          </button>
          <button
            :if={
              @mode == :failures && @result && @result.outcome != :passed &&
                is_map(@result[:observed]) && not @complete?
            }
            type="button"
            id="pipeline-test-review-accept"
            phx-click="review_accept"
            phx-target={@myself}
            disabled={@deciding? or @running?}
            title="The result of this run becomes the test's expectations"
            class="alternera-btn alternera-btn-success"
          >
            <.icon
              :if={@deciding?}
              name="hero-arrow-path"
              class="w-4 h-4 mr-1 animate-spin"
            /> Accept all changes
          </button>
          <button
            :if={@mode == :updates && @entry && not @complete?}
            type="button"
            id="pipeline-test-review-update-answer"
            phx-click="review_update_answer"
            phx-target={@myself}
            disabled={@deciding?}
            title="The saved answer takes the answer of the newer exchange, and the test runs again"
            class="alternera-btn alternera-btn-primary"
          >
            <.icon
              name={if @deciding?, do: "hero-arrow-path", else: "hero-arrow-down-on-square"}
              class={["w-4 h-4 mr-1", @deciding? && "animate-spin"]}
            /> Update the saved answer
          </button>
          <button
            :if={@mode == :updates && @entry && not @complete?}
            type="button"
            id="pipeline-test-review-dismiss"
            phx-click="review_dismiss"
            phx-target={@myself}
            disabled={@deciding?}
            title="Keep the saved answer; this change is not offered again"
            class="alternera-btn alternera-btn-danger-outline"
          >
            Dismiss
          </button>
          <button
            type="button"
            id="pipeline-test-review-previous"
            phx-click="review_previous"
            phx-target={@myself}
            disabled={(@index == 0 and @page_index == 0) or @deciding?}
            class="alternera-btn alternera-btn-secondary"
          >
            <.icon name="hero-chevron-left" class="w-4 h-4 mr-1" /> Previous
          </button>
          <button
            :if={@complete?}
            type="button"
            id="pipeline-test-review-close"
            phx-click="review_close"
            phx-target={@myself}
            class="alternera-btn alternera-btn-primary"
          >
            Close
          </button>
        </:actions>
      </.alternera_modal>
    </div>
    """
  end

  attr :failures, :list, required: true
  attr :page_index, :integer, required: true
  attr :masked, :boolean, required: true
  attr :tenant_wide?, :boolean, required: true
  attr :disabled, :boolean, required: true
  attr :pending, :any, default: nil, doc: "the verdict button being decided (`busy/2`)"
  attr :target, :any, required: true

  # Laid out as the Tests page's Review Changes, a page per step: Headers
  # Changed, Body Changed, then whatever else failed, each with its own update.
  defp failure_sections(assigns) do
    pages = pages(assigns.failures)
    page = Enum.at(pages, assigns.page_index) || hd(pages)
    groups = Enum.group_by(page.rows, &section/1)

    assigns =
      assign(assigns,
        page: page,
        page_count: length(pages),
        headers: Map.get(groups, :headers, []),
        bodies: Map.get(groups, :bodies, []),
        others: Map.get(groups, :others, [])
      )

    ~H"""
    <div id="pipeline-test-review-failures" class="space-y-6 text-sm">
      <div id="pipeline-test-review-page" class="flex items-baseline justify-between gap-2">
        <h3 class="font-semibold text-gray-900 dark:text-gray-100">{@page.title}</h3>
        <span
          :if={@page_count > 1}
          id="pipeline-test-review-page-position"
          class="text-xs text-gray-600 dark:text-gray-300"
        >
          Page {@page_index + 1} of {@page_count}
        </span>
      </div>
      <div
        :if={@headers != []}
        id="pipeline-test-review-headers"
        data-handled={to_string(handled?(@headers))}
        class={card_class(handled?(@headers))}
      >
        <h3 class="font-semibold text-gray-900 dark:text-gray-100 mb-2 flex items-center gap-2">
          Headers Changed <.handled_badge :if={handled?(@headers)} state={hd(@headers).handled} />
        </h3>
        <div class="space-y-2 max-h-[45vh] overflow-y-auto">
          <div
            :for={row <- @headers}
            data-header-row={row.name}
            data-muted={to_string(handled?([row]))}
            class={[
              "p-2 rounded",
              not handled?([row]) && "border-l-4 border-amber-500 bg-gray-50 dark:bg-gray-800"
            ]}
          >
            <div class="flex items-center justify-between gap-2">
              <span class="flex items-center gap-2">
                <span class={[
                  "font-medium",
                  if(handled?([row]),
                    do: "text-gray-500 dark:text-gray-400",
                    else: "text-gray-900 dark:text-gray-100"
                  )
                ]}>
                  {row.name}
                </span>
                <.handled_badge :if={handled?([row])} state={row.handled} />
              </span>
              <.row_actions
                row={row}
                disabled={@disabled}
                target={@target}
                pending={@pending}
                tenant_wide?={false}
              />
            </div>
            <p :if={@masked} class="text-xs text-gray-600 dark:text-gray-300">
              The values are recorded traffic, masked for you.
            </p>
            <div
              :if={not @masked and handled?([row])}
              class="mt-1 font-mono text-xs text-gray-500 dark:text-gray-400"
            >
              <div>- {shown(expected(row))}</div>
              <div>+ {shown(actual(row))}</div>
            </div>
            <div :if={not @masked and not handled?([row])} class="mt-1 font-mono text-xs">
              <div class="text-red-700 dark:text-red-300">- {shown(expected(row))}</div>
              <div class="text-blue-700 dark:text-blue-300">+ {shown(actual(row))}</div>
            </div>
          </div>
        </div>
        <.update_section
          :if={ids(@headers) != "" or handled?(@headers)}
          id="pipeline-test-review-update-headers"
          ids={ids(@headers)}
          disabled={@disabled or handled?(@headers)}
          target={@target}
          pending={@pending}
        >
          Accept all headers
        </.update_section>
      </div>

      <.failure_block
        :for={row <- @bodies}
        title="Body Changed"
        row={row}
        masked={@masked}
        tenant_wide?={@tenant_wide?}
        disabled={@disabled}
        target={@target}
        pending={@pending}
        update="Accept body"
      />
      <.failure_block
        :for={row <- @others}
        title={section_title(row)}
        row={row}
        masked={@masked}
        tenant_wide?={@tenant_wide?}
        disabled={@disabled}
        target={@target}
        pending={@pending}
        update="Accept"
      />
    </div>
    """
  end

  attr :title, :string, required: true
  attr :row, :map, required: true
  attr :masked, :boolean, required: true
  attr :tenant_wide?, :boolean, required: true
  attr :disabled, :boolean, required: true
  attr :pending, :any, default: nil, doc: "the verdict button being decided (`busy/2`)"
  attr :target, :any, required: true
  attr :update, :string, required: true

  defp failure_block(assigns) do
    assigns = assign(assigns, :lines, diff_lines(assigns.row, assigns.masked))

    ~H"""
    <div data-handled={to_string(handled?([@row]))} class={card_class(handled?([@row]))}>
      <h3 class="font-semibold text-gray-900 dark:text-gray-100 mb-2 flex items-center gap-2">
        {@title} <.handled_badge :if={handled?([@row])} state={@row.handled} />
      </h3>
      <p :if={not @masked and @lines == [] and reason_text(@row)} class="mb-2">
        {reason_text(@row)}
      </p>
      <div :if={@lines != []} class={[handled?([@row]) && "opacity-60"]}>
        <AssertionDiff.assertion_diff
          id={"pipeline-test-review-diff-#{@row.failure[:id]}"}
          lines={@lines}
          tall
        />
      </div>
      <p :if={@masked} class="text-gray-700 dark:text-gray-300">
        The values are recorded traffic, masked for you.
      </p>
      <div :if={@row.options != []} class="mt-3">
        <p class="text-xs text-gray-700 dark:text-gray-300 mb-1.5">
          Still changing — not covered by any ignore rule:
        </p>
        <div class="flex flex-wrap gap-1.5">
          <.row_actions
            row={@row}
            disabled={@disabled}
            target={@target}
            pending={@pending}
            tenant_wide?={@tenant_wide?}
            accept?={false}
          />
        </div>
      </div>
      <.update_section
        :if={@row.acceptable? or handled?([@row])}
        id={"pipeline-test-review-accept-#{@row.failure[:id]}"}
        ids={@row.failure[:id]}
        disabled={@disabled or handled?([@row])}
        target={@target}
        pending={@pending}
      >
        {@update}
      </.update_section>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :ids, :string, required: true
  attr :disabled, :boolean, required: true
  attr :pending, :any, default: nil, doc: "the verdict button being decided (`busy/2`)"
  attr :target, :any, required: true
  slot :inner_block, required: true

  defp update_section(assigns) do
    ~H"""
    <div class="mt-3 pt-3 border-t border-gray-200 dark:border-gray-700">
      <button
        type="button"
        id={@id}
        phx-click="review_accept_rows"
        phx-value-ids={@ids}
        phx-target={@target}
        disabled={@disabled}
        class={[
          "alternera-btn alternera-btn-primary alternera-btn-sm",
          busy(@pending, "accept:" <> @ids)
        ]}
      >
        <.busy_spinner />
        {render_slot(@inner_block)}
      </button>
    </div>
    """
  end

  attr :row, :map, required: true
  attr :disabled, :boolean, required: true
  attr :pending, :any, default: nil, doc: "the verdict button being decided (`busy/2`)"
  attr :target, :any, required: true
  attr :tenant_wide?, :boolean, required: true
  attr :accept?, :boolean, default: true

  defp row_actions(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-1.5">
      <%= for {field, n} <- @row.options do %>
        <button
          type="button"
          id={"pipeline-test-review-ignore-#{n}-test"}
          phx-click="review_ignore"
          phx-value-option={n}
          phx-value-scope="test"
          phx-target={@target}
          disabled={@disabled}
          title={"Always ignore #{field_name(field)} for this test"}
          class={[
            "alternera-btn alternera-btn-secondary alternera-btn-xs gap-1 font-mono",
            busy(@pending, "ignore:#{n}:test")
          ]}
        >
          <.busy_spinner />
          <.icon name="hero-eye-slash" class="w-3 h-3" /> Ignore {field_name(field)}
        </button>
        <button
          :if={@tenant_wide? and match?({:body, _, _}, field)}
          type="button"
          id={"pipeline-test-review-ignore-#{n}-tenant"}
          phx-click="review_ignore"
          phx-value-option={n}
          phx-value-scope="tenant"
          phx-target={@target}
          disabled={@disabled}
          title="Left out of the body comparison of every test of this tenant, mocks' too"
          class={[
            "alternera-btn alternera-btn-outline alternera-btn-xs font-mono",
            busy(@pending, "ignore:#{n}:tenant")
          ]}
        >
          <.busy_spinner /> Ignore {field_name(field)} for all tests
        </button>
      <% end %>
      <button
        :if={@accept? and @row.acceptable?}
        type="button"
        id={"pipeline-test-review-accept-#{@row.failure[:id]}"}
        phx-click="review_accept_rows"
        phx-value-ids={@row.failure[:id]}
        phx-target={@target}
        disabled={@disabled}
        class={[
          "alternera-btn alternera-btn-secondary alternera-btn-xs",
          busy(@pending, "accept:#{@row.failure[:id]}")
        ]}
      >
        <.busy_spinner /> Accept
      </button>
    </div>
    """
  end

  # The verdict button whose verdict is being decided spins
  # (`.alternera-busy` in assets/css/app.css); the others are disabled.
  defp busy(pending, key) when is_binary(pending) and pending == key,
    do: "alternera-busy alternera-busy-on"

  defp busy(_pending, _key), do: "alternera-busy"

  defp busy_spinner(assigns) do
    ~H"""
    <span class="alternera-busy-spinner hero-arrow-path w-3 h-3 mr-1 animate-spin" aria-hidden="true" />
    """
  end

  # Past the last item: all handled, or how many are not. A failure is
  # handled when its latest run here passed; an update when it left the
  # queue (`refresh_updates/2` reads the pending ones again).
  defp unhandled(:updates, queue, _outcomes), do: length(queue)

  defp unhandled(:failures, queue, outcomes),
    do: Enum.count(queue, &(Map.get(outcomes, item(&1)) != :passed))

  attr :mode, :atom, required: true
  attr :left, :integer, required: true
  attr :total, :integer, required: true

  defp review_end(%{left: 0} = assigns) do
    ~H"""
    <div
      id="pipeline-test-review-done"
      data-left="0"
      class="p-6 text-center rounded-lg bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-sky-500"
    >
      <.icon name="hero-check-circle" class="w-8 h-8 text-sky-700 dark:text-sky-400" />
      <p class="mt-2 text-sm font-medium text-sky-700 dark:text-sky-400">
        {if @mode == :updates, do: "All updates handled", else: "All failures handled"}
      </p>
      <p class="mt-1 text-xs text-gray-700 dark:text-gray-300">
        Nothing left in this review.
      </p>
    </div>
    """
  end

  defp review_end(assigns) do
    assigns = assign(assigns, :them, if(assigns.left == 1, do: "it", else: "them"))

    ~H"""
    <div
      id="pipeline-test-review-done"
      data-left={@left}
      class="p-6 text-center rounded-lg bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4 border-l-orange-500"
    >
      <.icon
        name="hero-exclamation-triangle"
        class="w-8 h-8 text-orange-700 dark:text-orange-400"
      />
      <p class="mt-2 text-sm font-medium text-orange-700 dark:text-orange-400">
        {left_text(@mode, @left, @total)}
      </p>
      <p class="mt-1 text-xs text-gray-700 dark:text-gray-300">
        End of the review. Go back with <strong>Previous</strong> to handle {@them}, or close
        and come back later.
      </p>
    </div>
    """
  end

  defp left_text(mode, left, total) do
    what = if mode == :updates, do: "update", else: "failure"
    count = if left == total, do: "#{left}", else: "#{left} of #{total}"
    "#{count} #{what}#{if total == 1, do: "", else: "s"} not handled"
  end

  attr :state, :atom, required: true

  defp handled_badge(%{state: :ignored} = assigns) do
    ~H"""
    <span class="alternera-pill alternera-pill-round alternera-pill-gray">
      <.icon name="hero-eye-slash" class="w-3 h-3 mr-1" /> Covered by ignore rules
    </span>
    """
  end

  defp handled_badge(%{state: :accepted} = assigns) do
    ~H"""
    <span class="alternera-pill alternera-pill-round alternera-pill-gray">
      <.icon name="hero-check" class="w-3 h-3 mr-1" /> Updated
    </span>
    """
  end

  defp handled_badge(assigns) do
    ~H"""
    <span class="alternera-pill alternera-pill-round alternera-pill-gray">No longer fails</span>
    """
  end

  defp handled?(rows), do: Enum.all?(rows, & &1[:handled])

  defp card_class(true),
    do:
      "p-4 rounded-lg bg-gray-50 dark:bg-gray-900/30 border border-gray-200 dark:border-gray-700"

  defp card_class(false),
    do:
      "p-4 rounded-lg bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 " <>
        "border-l-4 border-l-amber-500"

  defp section(%{failure: %{type: type}}) when type in ["response_header", "request_header"],
    do: :headers

  defp section(%{failure: %{type: type}}) when type in ["response_body", "request_body"],
    do: :bodies

  defp section(_row), do: :others

  defp section_title(%{failure: %{type: "step_input"}} = row),
    do: "Input of #{row.step.label} changed#{spy_part(row.assertion)}"

  defp section_title(%{failure: %{type: "step_output"}} = row),
    do: "Output of #{row.step.label} changed#{spy_part(row.assertion)}"

  defp section_title(%{step: %{label: label}} = row),
    do: String.capitalize("#{humanize(row.failure[:type])}") <> " of #{label} changed"

  defp section_title(row), do: String.capitalize("#{humanize(row.failure[:type])} changed")

  # The assertion's reason, or, for a spy on a step the saved pipeline no
  # longer has, that: no verdict here makes such a spy pass.
  defp reason_text(%{step: %{gone?: true}, assertion: %{"type" => type} = assertion})
       when type in ["step_input", "step_output"] do
    word = if type == "step_input", do: "input", else: "output"

    "Step #{assertion["step_id"]} is not in the saved pipeline any more, so it has no " <>
      "#{word}, and the test still spies on it. Edit the test to drop the spy or move it " <>
      "to another step."
  end

  defp reason_text(%{failure: failure}) do
    case failure[:reason] do
      nil -> nil
      reason -> to_string(reason)
    end
  end

  defp spy_part(assertion) do
    case Enum.reject(
           [assertion["side"], assertion["part"], assertion["header_name"] || assertion["path"]],
           &(&1 in [nil, ""])
         ) do
      [] -> ""
      words -> " (#{Enum.join(words, " ")})"
    end
  end

  defp ids(rows) do
    rows |> Enum.filter(& &1.acceptable?) |> Enum.map_join(",", & &1.failure[:id])
  end

  defp expected(%{spy: %{expected: expected}}), do: expected
  defp expected(%{failure: failure}), do: failure[:expected]

  defp actual(%{spy: %{actual: actual}}), do: actual
  defp actual(%{failure: failure}), do: failure[:actual]

  defp diff_lines(_failure, true), do: []

  defp diff_lines(failure, false) do
    with expected when not is_nil(expected) <- text(expected(failure)),
         actual when not is_nil(actual) <- text(actual(failure)) do
      DiffHelper.compute_diff(expected, actual)
    else
      nil -> []
    end
  end

  # A viewer who sees values (`masked` false) still sees each value the
  # tenant's lists hide in the test as its token, as the API and the Tests
  # panel show a failure (`PipelineTestApi.hide_failure/2`); the actions on a
  # row work on the failure as stored. A masked viewer sees no values at all.
  defp hiding(test, %{masked: false, tenant_id: tenant_id}) when is_binary(tenant_id),
    do: PipelineTestApi.failure_hiding(test, tenant_id)

  defp hiding(_test, _assigns), do: nil

  defp hidden_failure(failure, nil), do: failure

  defp hidden_failure(failure, hiding) do
    hidden = PipelineTestApi.hide_failure(failure, hiding)
    Map.merge(failure, Map.take(hidden, [:reason, :expected, :actual]))
  end

  defp hidden_spy(%{} = spy, {:tokens, _tenant_id, dictionary, _expectations}) do
    spy
    |> Map.update(:expected, nil, &MaskToken.hide(&1, dictionary))
    |> Map.update(:actual, nil, &MaskToken.hide(&1, dictionary))
  end

  defp hidden_spy(spy, _hiding), do: spy

  defp text(value) when is_binary(value), do: value
  defp text(value) when value in [nil, :missing], do: nil
  defp text(value), do: inspect(value, limit: :infinity, printable_limit: :infinity)

  defp field_name({_kind, _type, name}), do: name

  defp humanize(nil), do: ""
  defp humanize(value), do: value |> to_string() |> String.replace("_", " ")

  defp shown(:missing), do: "missing"
  defp shown(nil), do: "none"
  defp shown(value) when is_binary(value), do: String.slice(value, 0, 300)
  defp shown(value), do: inspect(value, limit: 20, printable_limit: 300)
end
