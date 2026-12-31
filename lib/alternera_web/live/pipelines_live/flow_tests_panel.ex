defmodule AlterneraWeb.PipelinesLive.FlowTestsPanel do
  @moduledoc """
  The flow's Tests mode (`FlowTests`): `panel/1`, left of the diagram, the
  pipeline's tests, each with the result of its run here and its latest
  stored one; `test_summary/1`, in the details column with nothing picked on the
  flow (`FlowTestSidebar`): what the run found, **History** and **Check
  staleness**. One test is always picked (`FlowTests`), its run drawn on the
  canvas. The pills are
  the editor's Tests panel's (`TestsPanel.outcome_pill/1`, sky for a
  pass and orange for a failure, the outcome always in words), and so is
  a failure's table (`TestsPanel.result_detail/1`), masked as there.

  Beside the runs, what the editor's Tests panel offers
  (`FlowTestActions`): **Run and save**, **Save as test** from the
  preview's exchange, **New test** (test edit mode, `FlowTestEditing`; a test's
  own Edit is the footer's), **Review failures** / **Review updates** (the Pipelines
  page's review), the schedule, and on a row **Accept new result** and
  **Delete**. The writing ones need the test-writing role.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.Components.HelpLink, only: [help_link: 1]

  alias Alternera.Pipelines.PreviewInputs
  alias Alternera.Pipelines.TestRun
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.PipelinesLive.FlowResults
  alias AlterneraWeb.PipelinesLive.FlowTestActions
  alias AlterneraWeb.PipelinesLive.FlowTestEditing
  alias AlterneraWeb.PipelinesLive.FlowTestProves
  alias AlterneraWeb.PipelinesLive.FlowTests
  alias AlterneraWeb.PipelinesLive.TestSchedule
  alias AlterneraWeb.PipelinesLive.TestsPanel

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, default: nil

  def panel(assigns) do
    tests =
      assigns.flow.tests || %{list: [], results: %{}, saved: %{}, running?: false, error: nil}

    assigns =
      assign(assigns,
        tests: tests,
        page: assigns.flow.tests_page,
        shown: FlowTests.shown(tests, assigns.flow.tests_page),
        picked: tests[:selected],
        against:
          cond do
            match?(%{dirty?: true}, assigns.flow.draft) -> "your draft"
            FlowRequestDraft.draft?(assigns.flow) -> "the request's draft"
            true -> "the saved pipeline"
          end,
        request_draft?: FlowRequestDraft.draft?(assigns.flow),
        summary: summary(tests),
        pipeline_id: to_string(assigns.flow.pipeline.id),
        can_write?: Map.get(tests, :can_write?, false),
        timezone: (assigns.current_user && Map.get(assigns.current_user, :timezone)) || "UTC",
        preview_exchange: FlowTestActions.preview_exchange(assigns.flow),
        failing_ids: FlowTests.failing_ids(tests),
        updates: tests |> Map.get(:updates, %{}) |> Map.values() |> Enum.sum()
      )

    ~H"""
    <aside
      id={"#{@id}-tests-panel"}
      class="alternera-flow-tests-list"
      aria-label="Tests"
      data-palette-section="Tests"
    >
      <div class="flex items-start gap-2 border-b border-gray-200 px-4 py-3 dark:border-gray-700">
        <div class="min-w-0 flex-1">
          <h2 class="text-base font-semibold text-gray-900 dark:text-white">Tests</h2>
          <p id={"#{@id}-tests-summary"} class="text-xs text-gray-500 dark:text-gray-400">
            {@summary} · run against {@against}, not stored
          </p>
        </div>
        <button
          type="button"
          id={"#{@id}-tests-run"}
          phx-click="flow_tests_run"
          phx-target={@target}
          disabled={@tests.running? or @tests.list == []}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs shrink-0"
        >
          <.icon
            name="hero-arrow-path"
            class={["w-3.5 h-3.5 mr-1", @tests.running? && "animate-spin"]}
          />
          {if @tests.running?, do: "Running…", else: "Run again"}
        </button>
        <.help_link topic={:pipeline_flow} />
      </div>
      <div class="min-h-0 flex-1 space-y-3 overflow-y-auto px-4 py-3 text-sm">
        <div id={"#{@id}-tests-actions"} class="flex flex-wrap items-center gap-1.5">
          <.alternera_button
            id={"#{@id}-tests-run-saved"}
            variant="outline"
            size="xs"
            phx-click="flow_tests_run_saved"
            phx-target={@target}
            disabled={Map.get(@tests, :saving?, false) or @tests.list == []}
            title={
              if @request_draft?,
                do:
                  "Run the tests on the request's drafts as saved, and store the results with the draft",
                else: "Run the tests on the pipeline as saved, and store the results"
            }
          >
            <.icon
              name={
                if Map.get(@tests, :saving?),
                  do: "hero-arrow-path",
                  else: "hero-archive-box-arrow-down"
              }
              class={["w-3.5 h-3.5 mr-1", Map.get(@tests, :saving?) && "animate-spin"]}
            /> Run and save
          </.alternera_button>
          <.alternera_button
            :if={@can_write? and @preview_exchange}
            id={"#{@id}-tests-save-preview"}
            variant="outline"
            size="xs"
            phx-click="flow_tests_save_preview"
            phx-target={@target}
            title={
              if @request_draft?,
                do: "Make a test for this request from the exchange the preview runs on",
                else: "Make a test of this pipeline from the exchange the preview runs on"
            }
            busy
          >
            <.icon name="hero-document-plus" class="w-3.5 h-3.5 mr-1" /> Save as test
          </.alternera_button>
          <.alternera_button
            :if={@can_write? and not @tests.masked?}
            id={"#{@id}-tests-new"}
            variant="outline"
            size="xs"
            phx-click="flow_test_new"
            phx-target={@target}
            title={
              if @request_draft?,
                do: "Write a test for this request by hand",
                else: "Write a test of this pipeline by hand"
            }
          >
            <.icon name="hero-plus" class="w-3.5 h-3.5 mr-1" /> New test
          </.alternera_button>
          <.review_failures
            :if={@can_write? and @failing_ids != [] and not @request_draft?}
            id={"#{@id}-tests-review"}
            flow_id={@id}
            flow={@flow}
          />
          <%!-- As Review failures: over the Workbench there, else on the
               Pipelines page. --%>
          <button
            :if={@can_write? and @updates > 0 and review_from(@id) == "workbench"}
            type="button"
            id={"#{@id}-tests-review-updates"}
            phx-click="open_test_review"
            phx-value-mode="updates"
            phx-value-pipeline={@pipeline_id}
            phx-value-tenant={@flow.tenant_id}
            class="alternera-btn alternera-btn-updates alternera-btn-sm gap-1.5"
            title="Review what newer traffic answers differently"
          >
            <.icon name="hero-clipboard-document-check" class="w-4 h-4" />
            Review {@updates} {if @updates == 1, do: "update", else: "updates"}
          </button>
          <.link
            :if={@can_write? and @updates > 0 and review_from(@id) != "workbench"}
            id={"#{@id}-tests-review-updates"}
            navigate={"/pipelines?" <> URI.encode_query(%{"test_review" => "updates", "test_review_from" => review_from(@id), "test_review_pipeline" => @pipeline_id})}
            class="alternera-btn alternera-btn-updates alternera-btn-sm gap-1.5"
            title="Review what newer traffic answers differently, on the Pipelines page"
          >
            <.icon name="hero-clipboard-document-check" class="w-4 h-4" />
            Review {@updates} {if @updates == 1, do: "update", else: "updates"}
          </.link>
        </div>
        <div
          :if={notice = Map.get(@tests, :notice)}
          id={"#{@id}-tests-notice"}
          role={if elem(notice, 0) == :error, do: "alert", else: "status"}
          class={[
            "flex items-start gap-2 rounded border border-gray-200 border-l-4 bg-white px-2.5 py-1.5 text-xs dark:border-gray-700 dark:bg-gray-900/60",
            case elem(notice, 0) do
              :error -> "border-l-orange-500 text-gray-800 dark:text-gray-100"
              :warning -> "border-l-amber-500 text-gray-800 dark:text-gray-100"
              _info -> "border-l-sky-500 text-gray-700 dark:text-gray-200"
            end
          ]}
        >
          <span class="flex-1">{elem(notice, 1)}</span>
          <button
            type="button"
            phx-click="flow_tests_dismiss"
            phx-target={@target}
            class="alternera-icon-btn"
            aria-label="Dismiss"
          >
            <.icon name="hero-x-mark" class="w-3.5 h-3.5" />
          </button>
        </div>
        <.schedule
          :if={Map.has_key?(@tests, :schedule) and not @request_draft?}
          id={@id}
          tests={@tests}
          can_write?={@can_write?}
          timezone={@timezone}
          target={@target}
        />
        <.callout :if={@tests.error} kind={:error} size={:sm}>{@tests.error}</.callout>
        <p
          :if={@request_draft?}
          id={"#{@id}-tests-draft-note"}
          class="text-xs text-gray-600 dark:text-gray-300"
        >
          Tests made here are for this request: they stay with its draft and do not count
          for the pipeline. The pipeline's own tests run on the draft too, and are changed
          on the pipeline. The request counts the stored result, made when you save or press <strong>Run and save</strong>.
        </p>
        <p
          :if={@tests.list == []}
          id={"#{@id}-tests-none"}
          class="text-xs text-gray-500 dark:text-gray-400"
        >
          This pipeline has no tests. <strong>Save as test</strong>
          makes one from the exchange the preview runs on, and <strong>New test</strong>
          writes one by hand.
        </p>
        <ul id={"#{@id}-tests"} class="space-y-1.5">
          <li :for={test <- @shown.rows} id={"#{@id}-test-#{test.id}"}>
            <button
              type="button"
              id={"#{@id}-test-#{test.id}-pick"}
              phx-click="flow_test_pick"
              phx-value-id={test.id}
              phx-target={@target}
              aria-pressed={to_string(@picked == test.id)}
              class={[
                "w-full rounded-md border px-2.5 py-1.5 text-left",
                if(@picked == test.id,
                  do: "border-blue-500 ring-1 ring-blue-500 dark:border-blue-400 dark:ring-blue-400",
                  else:
                    "border-gray-200 hover:border-blue-400 dark:border-gray-700 dark:hover:border-blue-500"
                )
              ]}
            >
              <span class="flex items-center gap-2">
                <span class="min-w-0 flex-1 truncate text-xs font-semibold text-gray-900 dark:text-white">
                  {test.name}
                </span>
                <.alternera_badge
                  :if={@request_draft? and FlowTests.own?(@flow, test)}
                  id={"#{@id}-test-#{test.id}-for-request"}
                  color="amber"
                  title="Written for this request: it stays with the draft"
                >
                  this request
                </.alternera_badge>
                <.alternera_badge
                  :if={TestRun.call?(test)}
                  id={"#{@id}-test-#{test.id}-call"}
                  color="sky"
                  title="A call test: runs the pipeline as a step of another calls it"
                >
                  call
                </.alternera_badge>
                <%!-- Pending staleness updates of its stubs, as the Tests
                     page marks a mock's (`TestStatus` the pipeline's). --%>
                <span
                  :if={(n = Map.get(@tests[:updates] || %{}, to_string(test.id), 0)) > 0}
                  id={"#{@id}-test-#{test.id}-row-updates"}
                  data-updates={n}
                  title="Newer recorded traffic answers this test's stubs differently"
                  class="alternera-pill alternera-pill-round alternera-pill-yellow shrink-0 text-[10px] font-semibold"
                >
                  <.icon name="hero-exclamation-circle" class="w-3 h-3 mr-0.5" />{updates_text(n)}
                </span>
                <.result_pill
                  id={"#{@id}-test-#{test.id}-result"}
                  test={test}
                  result={@tests.results[test.id]}
                  running?={@tests.running?}
                />
              </span>
              <span class="mt-0.5 flex items-center gap-2 text-[11px] text-gray-600 dark:text-gray-300">
                <span class="min-w-0 flex-1 truncate font-mono">{request_line(test)}</span>
                <span
                  :if={
                    total =
                      run_duration(@tests.results[test.id] || @tests.saved[test.id])
                  }
                  id={"#{@id}-test-#{test.id}-duration"}
                  title="How long the test's last run took"
                  class="shrink-0 tabular-nums"
                >
                  {total}
                </span>
                <span
                  :if={(saved = @tests.saved[test.id]) && is_nil(@tests.results[test.id])}
                  class="shrink-0"
                >
                  Last stored run: {TestsPanel.outcome_label(saved.outcome)}
                </span>
              </span>
            </button>
            <.test_actions
              id={"#{@id}-test-#{test.id}"}
              test={test}
              tests={@tests}
              can_write?={@can_write? and FlowTests.own?(@flow, test)}
              target={@target}
            />
          </li>
        </ul>
        <.request_tests
          :if={Map.get(@tests, :requests, []) != []}
          id={"#{@id}-tests-requests"}
          requests={@tests.requests}
          pipeline_id={@pipeline_id}
        />
      </div>
      <.alternera_pagination
        id={"#{@id}-tests-pager"}
        current_page={@page}
        has_next_page={@shown.has_next?}
        per_page={FlowTests.per_page()}
        page_event="flow_tests_page"
        target={@target}
      />
    </aside>
    """
  end

  # The tests written for open requests, which stay with each request's draft
  # and run there: their last stored outcome, and a link to that draft's Tests.
  attr :id, :string, required: true
  attr :requests, :list, required: true, doc: "`%{request, tests: [{test, stored result}]}`"
  attr :pipeline_id, :string, required: true

  defp request_tests(assigns) do
    ~H"""
    <section id={@id} class="space-y-2 border-t border-gray-200 pt-3 dark:border-gray-700">
      <h3 class="text-sm font-semibold text-gray-900 dark:text-white">For open requests</h3>
      <p class="text-xs text-gray-600 dark:text-gray-300">
        Written for a change that is not built yet. They run on the request's draft and do
        not count for this pipeline.
      </p>
      <div :for={%{request: request, tests: tests} <- @requests} class="space-y-1">
        <.item_link
          id={"#{@id}-#{request.id}"}
          item={
            FlowComponents.workbench_key(@pipeline_id, nil, request_draft: request.id, tab: :tests)
          }
          class="text-xs font-medium text-blue-600 hover:underline dark:text-blue-400"
        >
          {request.title}
        </.item_link>
        <ul class="space-y-1">
          <li
            :for={{test, saved} <- tests}
            id={"#{@id}-test-#{test.id}"}
            class="flex items-center gap-2 text-xs text-gray-700 dark:text-gray-200"
          >
            <span class="min-w-0 flex-1 truncate" title={test.name}>{test.name}</span>
            <span class={[
              "alternera-pill shrink-0",
              if(saved, do: TestsPanel.outcome_pill(saved.outcome), else: "alternera-pill-gray")
            ]}>
              {if saved, do: TestsPanel.outcome_label(saved.outcome), else: "Not run yet"}
            </span>
          </li>
        </ul>
      </div>
    </section>
    """
  end

  # What stays under a test's row, for a member who may write tests: Accept
  # new result (a failed run here). The rest, Delete included, is the test's
  # panel's (`test_summary/1`).
  attr :id, :string, required: true
  attr :test, :map, required: true
  attr :tests, :map, required: true
  attr :can_write?, :boolean, required: true
  attr :target, :any, default: nil

  defp test_actions(assigns) do
    result = assigns.tests.results[assigns.test.id]
    assigns = assign(assigns, :failed?, is_map(result) and result.outcome == :failed)

    ~H"""
    <div
      :if={@can_write? and @failed?}
      class="mt-1 flex flex-wrap items-center gap-x-3 gap-y-1 px-1 text-xs"
    >
      <button
        type="button"
        id={"#{@id}-accept"}
        phx-click="flow_test_accept"
        phx-value-id={@test.id}
        phx-target={@target}
        data-confirm="Make this run's result the test's expectations?"
        class="alternera-busy text-blue-600 hover:underline dark:text-blue-400"
      >
        <span
          class="alternera-busy-spinner hero-arrow-path w-3 h-3 mr-0.5 animate-spin"
          aria-hidden="true"
        /> Accept new result
      </button>
    </div>
    """
  end

  @doc """
  The test picked, under its fields in the details column: how its run
  here ended and why, its stored result, the scenarios it proves
  (`FlowTestProves`), its History, Check staleness and Delete.
  """
  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil
  attr :current_user, :any, default: nil

  def test_summary(assigns) do
    case FlowTests.picked(assigns.flow) do
      # A new test, on a pipeline with none picked: nothing stored to sum up.
      nil -> ~H""
      picked -> picked_summary(assigns, picked)
    end
  end

  defp picked_summary(assigns, {test, result}) do
    tests = assigns.flow.tests
    history = Map.get(tests, :history, %{})

    assigns =
      assign(assigns,
        test: test,
        result: result,
        tests: tests,
        row_id: "#{assigns.id}-test-#{test.id}",
        open?: Map.has_key?(history, test.id),
        rows: Map.get(history, test.id),
        saved: tests.saved[test.id],
        can_write?: Map.get(tests, :can_write?, false) and FlowTests.own?(assigns.flow, test),
        checking: Map.get(tests, :checking),
        updates: Map.get(Map.get(tests, :updates, %{}), to_string(test.id), 0),
        timezone: (assigns.current_user && Map.get(assigns.current_user, :timezone)) || "UTC"
      )

    ~H"""
    <div id={"#{@id}-test-panel"} class="mt-3 space-y-4 text-sm">
      <div class="space-y-4">
        <section class="space-y-1">
          <h3 class="alternera-flow-details-heading">Last run</h3>
          <.result_pill
            id={"#{@id}-test-panel-result"}
            test={@test}
            result={@result}
            running?={@tests.running?}
          />
          <p :if={@saved && is_nil(@result)} class="text-xs text-gray-600 dark:text-gray-300">
            Last stored run: {TestsPanel.outcome_label(@saved.outcome)}
          </p>
          <.timings id={"#{@id}-test-panel-timings"} run={@result || @saved} />
        </section>
        <%!-- On the diagram the strip under it has them (`FlowResults`). --%>
        <.failures :if={not FlowResults.failures?(@flow)} id={@id} flow={@flow} target={@target} />
        <FlowTestProves.section
          id={@id}
          test={@test}
          tests={@tests}
          can_write?={@can_write? and is_nil(@test.request_draft_id)}
          target={@target}
        />
        <section id={"#{@id}-test-panel-actions"} class="space-y-2">
          <div class="flex flex-wrap items-center gap-1.5">
            <.alternera_button
              id={"#{@row_id}-history-toggle"}
              variant="outline"
              size="xs"
              phx-click="flow_test_history"
              phx-value-id={@test.id}
              phx-target={@target}
              aria-expanded={to_string(@open?)}
            >
              History
            </.alternera_button>
            <.alternera_button
              :if={@can_write? and Map.get(@tests, :staleness?, false)}
              id={"#{@row_id}-staleness"}
              variant="outline"
              size="xs"
              phx-click="flow_test_staleness"
              phx-value-id={@test.id}
              phx-target={@target}
              disabled={not is_nil(@checking)}
              busy
              spinning={@checking == @test.id}
              title="Check the test's stubs against newer recorded traffic"
            >
              {if @checking == @test.id, do: "Checking…", else: "Check staleness"}
            </.alternera_button>
            <span
              :if={@updates > 0}
              id={"#{@row_id}-updates"}
              class="alternera-pill alternera-pill-round alternera-pill-yellow text-[10px] font-semibold"
            >
              <.icon name="hero-exclamation-circle" class="w-3 h-3 mr-0.5" />{updates_text(@updates)}
            </span>
            <.alternera_button
              :if={@can_write?}
              id={"#{@row_id}-delete"}
              variant="danger-outline"
              size="xs"
              phx-click="flow_test_delete"
              phx-value-id={@test.id}
              phx-target={@target}
              data-confirm={"Delete the test #{@test.name}?"}
              class="ml-auto"
              busy
            >
              <.icon name="hero-trash" class="h-3.5 w-3.5" /> Delete
            </.alternera_button>
          </div>
          <.history :if={@rows} id={@row_id} rows={@rows} timezone={@timezone} />
        </section>
      </div>
    </div>
    """
  end

  @doc """
  What did not hold in the picked test's run here, each expectation with
  Accept and Ignore for a member who may (`fixable?/2`); nothing for a run
  that passed. In the results strip under the diagram (`FlowResults`), else
  in the test's panel.
  """
  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true
  attr :target, :any, default: nil

  def failures(assigns) do
    {test, result} = FlowTests.picked(assigns.flow) || {nil, nil}

    assigns =
      assign(assigns,
        test: test,
        result: result,
        row_id: "#{assigns.id}-test-#{test && test.id}",
        fixable?: fixable?(assigns.flow, assigns.flow.tests)
      )

    ~H"""
    <TestsPanel.result_detail
      :if={@result}
      dom_id={@row_id}
      result={@result}
      masked={@flow.tests.masked?}
      tenant_id={@test.tenant_id}
      test={@test}
    >
      <%!-- Each failure fixed on its own, saved at once
           (`FlowTestActions.fix_accept/4`, `fix_ignore/6`): not on a
           draft's run, which the saved test must not take. --%>
      <:failure_actions :let={failure}>
        <div
          :if={@fixable? and failure[:id]}
          id={"#{@row_id}-fix-#{failure[:id]}"}
          class="flex flex-col items-stretch gap-1"
        >
          <.alternera_button
            id={"#{@row_id}-fix-#{failure[:id]}-accept"}
            variant="outline"
            size="xs"
            phx-click="flow_test_fix_accept"
            phx-value-test={@test.id}
            phx-value-failure={failure[:id]}
            phx-target={@target}
            title="Make the actual value this expectation's, and save the test"
            class="whitespace-nowrap"
            busy
          >
            Accept
          </.alternera_button>
          <.alternera_button
            :for={
              {{kind, name}, n} <- Enum.with_index(FlowTestActions.ignore_options(@test, failure))
            }
            id={"#{@row_id}-fix-#{failure[:id]}-ignore-#{n}"}
            variant="outline"
            size="xs"
            phx-click="flow_test_fix_ignore"
            phx-value-test={@test.id}
            phx-value-failure={failure[:id]}
            phx-value-kind={kind}
            phx-value-name={name}
            phx-target={@target}
            title={"Add an ignore rule to this test for #{name}, and save it"}
            class="whitespace-nowrap"
            busy
          >
            {if kind == "header", do: "Ignore header", else: "Ignore #{name}"}
          </.alternera_button>
        </div>
      </:failure_actions>
    </TestsPanel.result_detail>
    """
  end

  # A test's stored runs, newest first.
  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :timezone, :string, required: true

  defp history(assigns) do
    ~H"""
    <div id={"#{@id}-history"} class="mt-1 px-1">
      <p :if={@rows == []} class="text-xs text-gray-500 dark:text-gray-400">
        No stored runs yet: <strong>Run and save</strong> stores one.
      </p>
      <ol :if={@rows != []} class="space-y-1">
        <li
          :for={row <- @rows}
          id={"#{@id}-history-#{row.id}"}
          class="flex flex-wrap items-center gap-2 text-xs text-gray-700 dark:text-gray-300"
        >
          <span class="tabular-nums">{format_time(row.run_at, @timezone)}</span>
          <span
            data-outcome={row.outcome}
            class={["alternera-pill", TestsPanel.outcome_pill(row.outcome)]}
          >
            {TestsPanel.outcome_label(row.outcome)}
          </span>
          <span :if={row.version}>version {row.version}</span>
          <span :if={row[:duration_us]} class="tabular-nums">{format_us(row.duration_us)}</span>
        </li>
      </ol>
    </div>
    """
  end

  # The pipeline's test schedule: read-only for a member who may not write
  # tests, else with Set, Edit and Remove, and the form (`TestSchedule`).
  attr :id, :string, required: true
  attr :tests, :map, required: true
  attr :can_write?, :boolean, required: true
  attr :timezone, :string, required: true
  attr :target, :any, default: nil

  defp schedule(assigns) do
    ~H"""
    <div
      id={"#{@id}-tests-schedule"}
      class="rounded-md border border-gray-200 p-2.5 dark:border-gray-700"
    >
      <div class="flex flex-wrap items-center gap-2">
        <span class="inline-flex items-center gap-1 text-xs font-semibold text-gray-900 dark:text-gray-100">
          <.icon name="hero-clock" class="w-3.5 h-3.5" /> Schedule
        </span>
        <TestSchedule.summary
          :if={is_nil(@tests.schedule_form)}
          id={"#{@id}-tests-schedule-summary"}
          schedule={@tests.schedule}
          timezone={@timezone}
        />
        <div
          :if={@can_write? and is_nil(@tests.schedule_form)}
          class="ml-auto flex items-center gap-2"
        >
          <.alternera_button
            id={"#{@id}-tests-schedule-edit"}
            variant="outline"
            size="xs"
            phx-click="flow_tests_schedule"
            phx-value-do="edit"
            phx-target={@target}
            disabled={no_tests_to_schedule?(@tests)}
            title={
              if(no_tests_to_schedule?(@tests),
                do: "Add a test first: a schedule runs the pipeline's tests"
              )
            }
          >
            {if @tests.schedule, do: "Edit schedule", else: "Set schedule"}
          </.alternera_button>
          <button
            :if={@tests.schedule}
            type="button"
            id={"#{@id}-tests-schedule-remove"}
            phx-click="flow_tests_schedule"
            phx-value-do="remove"
            phx-target={@target}
            data-confirm="Remove this pipeline's test schedule?"
            class="alternera-btn alternera-btn-danger-outline alternera-btn-xs"
          >
            Remove
          </button>
        </div>
      </div>
      <TestSchedule.schedule_form
        :if={@can_write? and @tests.schedule_form}
        id={"#{@id}-tests-schedule-form"}
        form={@tests.schedule_form}
        on_change="flow_tests_schedule_change"
        on_submit="flow_tests_schedule_save"
        on_toggle="flow_tests_schedule_toggle"
        on_cancel="flow_tests_schedule_cancel"
        target={@target}
      />
    </div>
    """
  end

  # Where a run's time went (`TestRun.timings/0`): a run here or a stored
  # one, whose timings came back from the database under string keys.
  attr :id, :string, required: true
  attr :run, :map, default: nil

  defp timings(assigns) do
    assigns = assign(assigns, total: run_duration(assigns.run), rows: timing_rows(assigns.run))

    ~H"""
    <div :if={@total} id={@id} class="mt-2">
      <.alternera_detail_list layout="rows" size="xs">
        <:item label="Total"><span class="tabular-nums font-semibold">{@total}</span></:item>
        <:item :for={{key, label, us, title} <- @rows} label={label} title={title}>
          <span id={"#{@id}-#{key}"} class="tabular-nums">{format_us(us)}</span>
        </:item>
      </.alternera_detail_list>
    </div>
    """
  end

  @timing_phases [
    {"setup_us", "Setup",
     "Seeding the stores, reading the call stubs and preparing their pipelines, building the request"},
    {"match_us", "Matching", "Matching the pipelines the cascade tried"},
    {"prepare_us", "Preparing", "Preparing the pipelines that matched"},
    {"request_us", "Request head", "The matched pipelines' request head steps"},
    {"request_body_us", "Request body",
     "The request body phase: a flow whose steps read the body runs them here"},
    {"response_us", "Response", "The upstream stub and the response side, head and body"},
    {"collect_us", "Collecting", "Reading back the run's call answer and its store writes"},
    {"assert_us", "Assertions", "Comparing the run with the test's expectations"}
  ]

  defp timing_rows(%{} = run) do
    timings = Map.get(run, :timings) || %{}
    by_name = Map.new(timings, fn {key, value} -> {to_string(key), value} end)

    measured =
      for {key, label, title} <- @timing_phases,
          is_integer(us = by_name[key]),
          do: {key, label, us, title}

    case Map.get(run, :duration_us) do
      total when is_integer(total) and measured != [] ->
        rest = total - Enum.sum(Enum.map(measured, &elem(&1, 2)))

        measured ++
          [{"other_us", "Other", max(rest, 0), "The run's own cost: its task, its private store"}]

      _none ->
        measured
    end
  end

  defp timing_rows(_none), do: []

  defp run_duration(%{duration_us: us}) when is_integer(us), do: format_us(us)
  defp run_duration(_none), do: nil

  attr :id, :string, required: true
  attr :test, :map, required: true
  attr :result, :map, default: nil
  attr :running?, :boolean, required: true

  defp result_pill(%{test: %{enabled: false}} = assigns) do
    ~H"""
    <span id={@id} class="alternera-pill alternera-pill-gray shrink-0">Test disabled</span>
    """
  end

  defp result_pill(%{result: nil} = assigns) do
    ~H"""
    <span id={@id} class="alternera-pill alternera-pill-gray shrink-0">
      {if @running?, do: "Running…", else: "Not run"}
    </span>
    """
  end

  defp result_pill(assigns) do
    ~H"""
    <span
      id={@id}
      data-outcome={@result.outcome}
      class={["alternera-pill shrink-0", TestsPanel.outcome_pill(@result.outcome)]}
    >
      {TestsPanel.outcome_label(@result.outcome)}
    </span>
    """
  end

  # The test's request: its method and path.
  # A call test's line: the parameters it passes.
  defp request_line(%{input: %{"kind" => "call"} = input}) do
    case input["inputs"] || %{} do
      inputs when map_size(inputs) == 0 ->
        "call, no parameters"

      inputs ->
        "call " <>
          Enum.map_join(Enum.sort(inputs), ", ", fn {name, value} ->
            "#{name}=#{PreviewInputs.text(value)}"
          end)
    end
  end

  defp request_line(%{input: %{} = input}) do
    method = input["method"] || input[:method] || "GET"
    url = input["url"] || input[:url] || ""
    path = URI.parse(url).path || url
    "#{String.upcase(to_string(method))} #{path}"
  end

  defp request_line(_test), do: ""

  defp format_time(nil, _timezone), do: ""

  defp format_time(at, timezone) do
    case DateTime.shift_zone(at, timezone) do
      {:ok, local} -> Calendar.strftime(local, "%Y-%m-%d %H:%M")
      _unknown -> Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
    end
  end

  # Set schedule with no tests: a schedule runs the tests, so there is
  # nothing for it to run. A schedule already set stays editable and
  # removable.
  defp no_tests_to_schedule?(%{list: [], schedule: nil}), do: true
  defp no_tests_to_schedule?(_tests), do: false

  defp summary(%{list: []}), do: "No tests"

  defp summary(%{running?: true}), do: "Running"

  defp summary(%{results: results} = tests) when map_size(results) == 0,
    do: "#{length(tests.list)} #{if length(tests.list) == 1, do: "test", else: "tests"}"

  defp summary(tests) do
    failing = FlowTests.failing(%{tests: tests})
    passing = Enum.count(tests.results, fn {_id, r} -> r.outcome == :passed end)

    if failing > 0, do: "#{failing} failing, #{passing} passing", else: "#{passing} passing"
  end

  attr :id, :string, required: true
  attr :flow_id, :string, required: true, doc: "the flow's DOM id"
  attr :flow, :map, required: true

  @doc """
  The red **Review N failures** link, as on the Tests page: on the Tests tab's
  panel, and after the tabs on the others. Closing the review comes back to
  the tab it was opened from.
  """
  def review_failures(assigns) do
    tests = assigns.flow.tests

    assigns =
      assign(assigns,
        failing_ids: FlowTests.failing_ids(tests),
        query: %{
          "test_review" => "failures",
          "test_review_from" => review_from(assigns.flow_id),
          "test_review_tab" => to_string(assigns.flow.details_tab),
          "test_review_pipeline" => to_string(assigns.flow.pipeline.id)
        },
        class:
          "inline-flex items-center gap-1.5 px-3 py-1.5 text-xs font-medium rounded-md bg-red-100 dark:bg-red-900/40 text-red-800 dark:text-red-200 border border-red-300 dark:border-red-700 hover:bg-red-200 dark:hover:bg-red-900/60"
      )

    ~H"""
    <%!-- In the Workbench the review opens over it (`WorkbenchLive`'s
         `open_test_review`, the event going to the Workbench's own view:
         no phx-target); on the flow's page, on the Pipelines page. --%>
    <button
      :if={review_from(@flow_id) == "workbench"}
      type="button"
      id={@id}
      phx-click="open_test_review"
      phx-value-mode="failures"
      phx-value-pipeline={@query["test_review_pipeline"]}
      phx-value-tenant={@flow.tenant_id}
      phx-value-tests={Enum.join(@failing_ids, ",")}
      class={@class}
      title="Review the failing tests"
    >
      <.icon name="hero-x-circle" class="w-4 h-4" />
      Review {length(@failing_ids)} failure{if length(@failing_ids) == 1, do: "", else: "s"}
    </button>
    <.link
      :if={review_from(@flow_id) != "workbench"}
      id={@id}
      navigate={"/pipelines?" <> URI.encode_query(Map.put(@query, "test_review_tests", Enum.join(@failing_ids, ",")))}
      class={@class}
      title="Review the failing tests, on the Pipelines page"
    >
      <.icon name="hero-x-circle" class="w-4 h-4" />
      Review {length(@failing_ids)} failure{if length(@failing_ids) == 1, do: "", else: "s"}
    </.link>
    """
  end

  @doc """
  Whether a failed expectation of the picked test's run offers Accept
  and Ignore, saved at once: a member who may write tests and sees the
  values, a run of the saved pipeline (not of a draft with unsaved
  changes) and no test being edited, whose draft would not hold the change.
  """
  @spec fixable?(map(), map()) :: boolean()
  def fixable?(flow, tests) do
    Map.get(tests, :can_write?, false) and not Map.get(tests, :masked?, true) and
      not match?(%{dirty?: true}, flow.draft) and FlowTestEditing.editing(flow) == nil and
      picked_own?(flow)
  end

  # On a request's draft the pipeline's own tests are not changed.
  defp picked_own?(flow) do
    case FlowTests.picked(flow) do
      {test, _result} -> FlowTests.own?(flow, test)
      nil -> true
    end
  end

  defp updates_text(1), do: "1 update"
  defp updates_text(n), do: "#{n} updates"

  # Where closing the review goes back to: a Workbench tab's ids start so.
  defp review_from("workbench-" <> _rest), do: "workbench"
  defp review_from(_id), do: "flow"
end
