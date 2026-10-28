defmodule AlterneraProxyWeb.PipelinesLive.TestReview do
  @moduledoc """
  The failure review of pipeline tests (spec 067 S5, FR-035): the failing
  tests of a scope, one by one, in a modal (`#pipeline-test-review`).

  The Pipelines page renders this component once and opens it with
  `open/2` from three places: its **Review failures** button (scope
  `:all`), a tree node's **Review failures** action (`{:labels, pairs}`)
  and the editor's Tests panel (`{:pipeline, id}`, sent to the page as
  `{:pipeline_test_review, scope}`).

  The queue is `PipelineTests.failing_tests/2`: the enabled tests whose
  latest STORED run failed. Each item opens with a fresh run on the saved
  pipelines (`PipelineTests.run/2`, off the LiveView process with
  `start_async/3`): a stored result is JSON and cannot be accepted, and the
  fresh one is what the verdicts take. For each failing expectation the
  modal shows its type, expected and actual (masked for a viewer who sees
  recorded values masked, as the Tests panel does) and the **Ignore this
  field** options `PipelineTests.ignorable/2` offers: a header in this
  test, a body path in this test or in every test of the tenant.
  **Accept new result** makes the run's result the expectations. Both
  verdicts (`Testing.Review.accept_pipeline_result/3`,
  `ignore_pipeline_field/4`) write with the `updated_at` of the test on
  screen; a test somebody changed in between is refused (`{:stale, by}`),
  said, read again and run again. After a verdict the item runs again and
  shows what it does now ("Passes now"); **Next** goes on, and past the
  last item the modal says "All failures handled".

  While the modal is open the page is a client of the tenant's shared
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

  use AlterneraProxyWeb, :live_component

  require Logger

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Review.Session, as: ReviewSession
  alias AlterneraProxy.Review.Sessions, as: ReviewSessions
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxy.Testing.Review
  alias AlterneraProxyWeb.NotificationHelpers
  alias AlterneraProxyWeb.PipelinesLive.EditingPresence
  alias AlterneraProxyWeb.PipelinesLive.TestReviewUpdate
  alias AlterneraProxyWeb.PipelinesLive.TestsPanel
  alias AlterneraProxyWeb.TestWriteAccess

  @component_id "pipeline-test-review-component"

  @doc "The id the Pipelines page renders this component under."
  def component_id, do: @component_id

  @doc "Opens the review of `scope`'s failing tests (from the page's process)."
  def open(scope), do: send_update(__MODULE__, id: @component_id, open: scope)

  @doc "Opens the review of `scope`'s staleness updates (from the page's process)."
  def open_updates(scope), do: send_update(__MODULE__, id: @component_id, open_updates: scope)

  @doc "Forwards a review session message (`{:review, tenant_id, message}`)."
  def review_message(message),
    do: send_update(__MODULE__, id: @component_id, review_message: message)

  @doc "Forwards a verdict somebody made (`{:review_decided, event}`)."
  def review_decided(event),
    do: send_update(__MODULE__, id: @component_id, review_decided: event)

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
     |> assign_new(:scope, fn -> nil end)
     |> assign_new(:queue, fn -> [] end)
     |> assign_new(:index, fn -> 0 end)
     |> assign_new(:names, fn -> %{} end)
     |> assign_new(:result, fn -> nil end)
     |> assign_new(:failures, fn -> [] end)
     |> assign_new(:run_generation, fn -> 0 end)
     |> assign_new(:running?, fn -> false end)
     |> assign_new(:deciding?, fn -> false end)
     |> assign_new(:masked, fn -> true end)
     |> assign_new(:tenant_wide?, fn -> false end)
     |> assign_new(:subscribed?, fn -> false end)
     |> assign_review_defaults()}
  end

  defp assign_review_defaults(socket) do
    socket
    |> assign_new(:review_session, fn -> nil end)
    |> assign_new(:review_client_id, fn -> nil end)
    |> assign_new(:review_clients, fn -> [] end)
    |> assign_new(:review_focus, fn -> nil end)
    |> assign_new(:review_join_tried?, fn -> false end)
  end

  # ── opening ────────────────────────────────────────────────────────────

  defp start(socket, scope, mode) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case access(socket, "open", mode) do
      :granted ->
        case queue(mode, scope, tenant_id) do
          [] ->
            NotificationHelpers.notify_info(socket, nothing_text(mode))

          tests ->
            socket
            |> assign(
              open?: true,
              mode: mode,
              complete?: false,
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
        NotificationHelpers.notify_error(socket, message)
    end
  end

  defp queue(:failures, scope, tenant_id), do: PipelineTests.failing_tests(scope, tenant_id)
  defp queue(:updates, scope, tenant_id), do: PipelineTests.pending_updates(scope, tenant_id)

  defp nothing_text(:failures), do: "No failures to review"
  defp nothing_text(:updates), do: "No updates to review"

  defp pipeline_names(tenant_id) do
    for pipeline <- PipelineTests.tenant_pipelines(tenant_id),
        into: %{},
        do: {to_string(pipeline.id), pipeline[:name]}
  end

  defp open_current(socket) do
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
    |> assign(run_generation: generation, running?: true, result: nil, failures: [])
    |> start_async(:review_run, fn ->
      {generation, test.id, PipelineTests.run(test, tenant_id)}
    end)
  end

  @impl true
  def handle_async(:review_run, {:ok, {generation, test_id, result}}, socket) do
    current = current(socket.assigns)

    if (generation == socket.assigns.run_generation and current) && current.id == test_id do
      {:noreply,
       assign(socket,
         running?: false,
         result: result,
         failures: failures(current, result)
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
    socket = assign(socket, :deciding?, false)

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
     |> assign(:deciding?, false)
     |> NotificationHelpers.notify_error("The test could not be changed")}
  end

  def handle_async(:review_update_verdict, {:ok, {candidate_id, what, outcome}}, socket) do
    socket = assign(socket, :deciding?, false)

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
     |> assign(:deciding?, false)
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

    case Ash.get(PipelineTest, test_id, load: :stubs, actor: user, tenant: tenant_id) do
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
  # numbered across the item (`pipeline-test-review-ignore-<n>-…`).
  defp failures(test, %{outcome: :failed} = result) do
    {rows, _next} =
      result.detail
      |> Map.get(:failed)
      |> List.wrap()
      |> Enum.map_reduce(0, fn failure, n ->
        fields = PipelineTests.ignorable(test, failure)
        options = Enum.with_index(fields, n)
        {%{failure: failure, options: options}, n + length(fields)}
      end)

    rows
  end

  defp failures(_test, _result), do: []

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
       decide(socket, test, "Accepted the new result", fn ->
         Review.accept_pipeline_result(test, result, opts)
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
  defp verdict_opts(socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    [actor: user, tenant: tenant_id, origin: origin(socket)]
  end

  # The review session's client id; a view reviewing alone (no session)
  # has none and is named by its LiveView process instead.
  defp origin(socket), do: socket.assigns.review_client_id || self()

  defp decide(socket, test, what, fun) do
    test_id = test.id

    socket
    |> assign(:deciding?, true)
    |> start_async(:review_verdict, fn -> {test_id, what, fun.()} end)
  end

  defp ignored_text({_kind, _type, field}, :test), do: "#{field} is ignored in this test"
  defp ignored_text({_kind, _type, field}, :tenant), do: "#{field} is ignored in every test"

  defp step(socket, direction) do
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
    socket
    |> leave_review_session()
    |> unsubscribe()
    |> assign(
      open?: false,
      complete?: false,
      update_exchange: nil,
      update_options: [],
      queue: [],
      index: 0,
      result: nil,
      failures: [],
      running?: false,
      deciding?: false,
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
      case Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, tests_topic(socket)) do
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
    Phoenix.PubSub.unsubscribe(AlterneraProxy.PubSub, tests_topic(socket))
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

    with {:ok, pid} <- ReviewSessions.open(tenant_id),
         {:ok, client_id, snapshot} <-
           ReviewSession.join(pid, socket.assigns.current_user, pid: self()) do
      assign(socket,
        review_session: pid,
        review_client_id: client_id,
        review_clients: snapshot.clients
      )
    else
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
      review_client_id: nil,
      review_clients: [],
      review_focus: nil,
      review_join_tried?: false
    )
  end

  defp sync_review_focus(socket) do
    item = socket.assigns |> current() |> then(&(&1 && item(&1)))

    if socket.assigns.review_client_id && item != socket.assigns.review_focus do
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
      %{review_session: pid, review_client_id: client_id}
      when is_pid(pid) and is_binary(client_id) ->
        try do
          {{:ok, fun.(pid, client_id)}, socket}
        catch
          :exit, reason ->
            Logger.error(
              "[PipelinesLive.TestReview] Review session #{what} failed: #{inspect(reason)}; " <>
                "reviewing alone"
            )

            {:exit,
             assign(socket, review_session: nil, review_client_id: nil, review_clients: [])}
        end

      _ ->
        {:none, socket}
    end
  end

  defp claimed_by_others(socket) do
    me = socket.assigns.review_client_id

    socket.assigns.review_clients
    |> Enum.reject(&(&1.id == me or is_nil(&1.focus)))
    |> MapSet.new(& &1.focus)
  end

  defp handle_review_message(%{assigns: %{review_client_id: nil}} = socket, _message), do: socket

  defp handle_review_message(socket, {:presence, clients}),
    do: assign(socket, :review_clients, clients)

  # Agents' proposals are the Tests page's; this review has none to take.
  defp handle_review_message(socket, {:proposals, _proposals}), do: socket

  defp handle_review_message(socket, message) do
    Logger.warning(
      "[PipelinesLive.TestReview] Unexpected review session message: #{inspect(message)}"
    )

    socket
  end

  # Where each other client is, for its chip (`EditingPresence.header/1`).
  defp review_places(assigns) do
    queue = Enum.map(assigns.queue, &item/1)
    shown = assigns |> current() |> then(&(&1 && item(&1)))
    total = length(queue)

    for client <- assigns.review_clients,
        client.id != assigns.review_client_id,
        place = review_place(client.focus, shown, queue, total),
        into: %{},
        do: {client.id, place}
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
            :if={@review_clients != []}
            id="pipeline-test-review-presence"
            class="flex min-w-0 items-center"
          >
            <EditingPresence.header
              id_prefix="pipeline-test-review-chips"
              clients={@review_clients}
              me={@review_client_id}
              noun="review"
              places={@places}
              jump="review_jump"
              jump_target={@myself}
            />
          </div>
        </:title_extra>
        <:body>
          <div
            :if={@complete?}
            id="pipeline-test-review-done"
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

          <div :if={@test && not @complete?} class="space-y-4">
            <div class={[
              "flex items-center justify-between gap-3 px-3 py-2 rounded-lg bg-white dark:bg-gray-900/60 border border-gray-200 dark:border-gray-700 border-l-4",
              if(@mode == :updates, do: "border-l-amber-500", else: "border-l-orange-500")
            ]}>
              <div class="min-w-0 flex-1 text-xs text-gray-900 dark:text-gray-100">
                <div id="pipeline-test-review-position" class="font-semibold">
                  {@index + 1} of {length(@queue)}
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
                class={["ap-pill", TestsPanel.outcome_pill(@result.outcome)]}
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

            <table
              :if={@failures != []}
              id="pipeline-test-review-failures"
              class="ap-table ap-table-compact text-xs"
            >
              <thead>
                <tr>
                  <th>Expectation</th>
                  <th>Expected</th>
                  <th>Actual</th>
                  <th>Why</th>
                  <th>Ignore this field</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={row <- @failures}>
                  <td>{humanize(row.failure[:type])}</td>
                  <td class="font-mono break-all">
                    {if @masked, do: DataMasker.mask_value(), else: shown(row.failure[:expected])}
                  </td>
                  <td class="font-mono break-all">
                    {if @masked, do: DataMasker.mask_value(), else: shown(row.failure[:actual])}
                  </td>
                  <td>
                    {if @masked,
                      do: "The values are recorded traffic, masked for you.",
                      else: row.failure[:reason] && to_string(row.failure[:reason])}
                  </td>
                  <td>
                    <div class="flex flex-col items-start gap-1">
                      <%= for {field, n} <- row.options do %>
                        <button
                          type="button"
                          id={"pipeline-test-review-ignore-#{n}-test"}
                          phx-click="review_ignore"
                          phx-value-option={n}
                          phx-value-scope="test"
                          phx-target={@myself}
                          disabled={@deciding? or @running?}
                          class="ap-btn ap-btn-outline ap-btn-xs"
                        >
                          <span>Ignore <span class="font-mono">{field_name(field)}</span> in this test</span>
                        </button>
                        <button
                          :if={@tenant_wide? and match?({:body, _, _}, field)}
                          type="button"
                          id={"pipeline-test-review-ignore-#{n}-tenant"}
                          phx-click="review_ignore"
                          phx-value-option={n}
                          phx-value-scope="tenant"
                          phx-target={@myself}
                          disabled={@deciding? or @running?}
                          title="Left out of the body comparison of every test of this tenant, mocks' too"
                          class="ap-btn ap-btn-outline ap-btn-xs"
                        >
                          <span>Ignore <span class="font-mono">{field_name(field)}</span>
                          in every test</span>
                        </button>
                      <% end %>
                      <span :if={row.options == []} class="text-gray-500 dark:text-gray-400">
                        Accept, or fix the pipeline
                      </span>
                    </div>
                  </td>
                </tr>
              </tbody>
            </table>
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
            class="ap-btn ap-btn-secondary"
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
            class="ap-btn ap-btn-primary"
          >
            <.icon
              name={if @deciding?, do: "hero-arrow-path", else: "hero-check"}
              class={["w-4 h-4 mr-1", @deciding? && "animate-spin"]}
            /> Accept new result
          </button>
          <button
            :if={@mode == :updates && @entry && not @complete?}
            type="button"
            id="pipeline-test-review-update-answer"
            phx-click="review_update_answer"
            phx-target={@myself}
            disabled={@deciding?}
            title="The saved answer takes the answer of the newer exchange, and the test runs again"
            class="ap-btn ap-btn-primary"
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
            class="ap-btn ap-btn-danger-outline"
          >
            Dismiss
          </button>
          <button
            type="button"
            id="pipeline-test-review-previous"
            phx-click="review_previous"
            phx-target={@myself}
            disabled={@index == 0 or @deciding?}
            class="ap-btn ap-btn-secondary"
          >
            <.icon name="hero-chevron-left" class="w-4 h-4 mr-1" /> Previous
          </button>
          <button
            :if={@complete?}
            type="button"
            id="pipeline-test-review-close"
            phx-click="review_close"
            phx-target={@myself}
            class="ap-btn ap-btn-primary"
          >
            Close
          </button>
        </:actions>
      </.alternera_modal>
    </div>
    """
  end

  defp field_name({_kind, _type, name}), do: name

  defp humanize(nil), do: ""
  defp humanize(value), do: value |> to_string() |> String.replace("_", " ")

  defp shown(:missing), do: "missing"
  defp shown(nil), do: "none"
  defp shown(value) when is_binary(value), do: String.slice(value, 0, 300)
  defp shown(value), do: inspect(value, limit: 20, printable_limit: 300)
end
