defmodule ReactiveProxyWeb.PipelinesLive.TestsPanel do
  @moduledoc """
  The pipeline editor's **Tests** panel (spec 067 P1, FR-031): the tests
  of the pipeline being edited (`Testing.PipelineTest`), each with its
  name, the method and path of its input and the result of its last run
  in this editor.

  **Run all** and a test's **Run** run against the DRAFT: the tenant's
  pipelines in stored form (`PipelineTests.tenant_pipelines/1`) with the
  edited pipeline's entry replaced by the editor's current state
  (`draft_pipelines/1`, `Editor.preview_pipeline/1` plus the priority and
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

  import Phoenix.LiveView, only: [start_async: 3]
  import ReactiveProxyWeb.Components.Callout, only: [callout: 1]
  import ReactiveProxyWeb.Components.HelpLink, only: [help_link: 1]
  import ReactiveProxyWeb.Components.Icon, only: [icon: 1]

  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.MaskingAccess
  alias ReactiveProxy.Testing.PipelineTest
  alias ReactiveProxy.Testing.PipelineTests
  alias ReactiveProxyWeb.Components.SavePipelineTest
  alias ReactiveProxyWeb.NotificationHelpers
  alias ReactiveProxyWeb.ObservatoryLive.StatusColours
  alias ReactiveProxyWeb.PipelinesLive.Editor
  alias ReactiveProxyWeb.TestWriteAccess

  @events ~w(toggle_tests tests_run_all tests_run tests_accept tests_delete save_pipeline_test)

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
    {:noreply, if(socket.assigns.show_tests, do: load(socket), else: socket)}
  end

  def handle_event("tests_run_all", _params, socket) do
    socket = load(socket)
    tests = Enum.filter(socket.assigns.tests_list || [], &(&1.enabled != false))
    {:noreply, run(socket, tests, :all)}
  end

  def handle_event("tests_run", %{"id" => id}, socket) do
    case find(socket, id) do
      nil -> {:noreply, missing(socket, "tests_run", id)}
      test -> {:noreply, run(socket, [test], test.id)}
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
          {:noreply, socket |> assign(show_tests: true, tests_list: nil) |> load()}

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

  defp destroy(test, user, tenant_id) do
    case PipelineTest.destroy(test, actor: user, tenant: tenant_id) do
      :ok -> :ok
      {:ok, _destroyed} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp access(socket, event) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        :granted

      access ->
        TestWriteAccess.log_refusal("PipelinesLive.TestsPanel #{event}", user, tenant_id, access)
        {:refused, TestWriteAccess.refusal_message(access, "change tests")}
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

  defp find(socket, id),
    do: Enum.find(socket.assigns.tests_list || [], &(to_string(&1.id) == id))

  # The pipeline's tests, read once until something changes them.
  defp load(%{assigns: %{tests_list: list}} = socket) when is_list(list), do: socket

  defp load(socket) do
    %{current_user: user, tenant_id: tenant_id, pipeline: pipeline} = socket.assigns

    case pipeline.id &&
           PipelineTest.list_for_pipeline(pipeline.id, actor: user, tenant: tenant_id) do
      nil ->
        assign(socket, :tests_list, [])

      {:ok, tests} ->
        assign(socket, :tests_list, Enum.sort_by(tests, & &1.inserted_at, DateTime))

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

  # ── running ────────────────────────────────────────────────────────────

  defp run(socket, [], _what), do: socket

  defp run(socket, tests, what) do
    tenant_id = socket.assigns.tenant_id
    draft = draft_pipeline(socket)
    generation = socket.assigns.tests_generation + 1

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

  # The pipeline as the editor holds it, in stored form: the preview's
  # pipeline, plus the priority and the enabled switch, which decide
  # where it stands in the cascade and whether it runs.
  defp draft_pipeline(socket) do
    form = socket.assigns.form.source

    [:priority, :enabled]
    |> Enum.map(&{&1, Ecto.Changeset.get_field(form, &1)})
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
    |> then(&Map.merge(Editor.preview_pipeline(socket), &1))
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

  @doc "The Tests toggle in the editor's heading, beside History."
  attr :open, :boolean, required: true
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
        @open && "rp-pill-indigo",
        !@open &&
          "bg-gray-100 text-gray-600 hover:bg-gray-200 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600"
      ]}
    >
      <.icon name="hero-check-badge" class="w-3.5 h-3.5 mr-1" /> Tests
    </button>
    """
  end

  @doc "The panel, under the editor's columns."
  attr :tests, :list, default: nil
  attr :results, :map, required: true
  attr :running, :any, default: nil
  attr :can_write, :boolean, default: false
  attr :masked, :boolean, default: true
  attr :target, :any, required: true
  attr :dom_prefix, :string, default: "", doc: "put before every DOM id here"

  def panel(assigns) do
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
          <span
            :if={@running}
            id={@dom_prefix <> "pipeline-tests-running"}
            role="status"
            class="inline-flex items-center text-xs text-gray-500 dark:text-gray-300"
          >
            <.icon name="hero-arrow-path" class="w-3.5 h-3.5 mr-1 animate-spin" /> Running…
          </span>
          <button
            type="button"
            id={@dom_prefix <> "pipeline-tests-run-all"}
            phx-click="tests_run_all"
            phx-target={@target}
            disabled={@running != nil or @tests in [nil, []]}
            class="rp-btn rp-btn-primary rp-btn-xs"
          >
            <.icon name="hero-play" class="w-3.5 h-3.5 mr-1" /> Run all
          </button>
        </div>
      </div>
      <p class="mt-1 text-xs text-gray-500 dark:text-gray-300">
        A run tests the pipeline as it stands in the editor, saved or not, on each test's recorded request and answers. Nothing is sent, and the draft's results are not stored.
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
          running={@running in [:all, test.id]}
          busy={@running != nil}
          can_write={@can_write}
          masked={@masked}
          target={@target}
        />
      </ul>
    </section>
    """
  end

  attr :test, :map, required: true
  attr :result, :map, default: nil
  attr :running, :boolean, required: true
  attr :busy, :boolean, required: true
  attr :can_write, :boolean, required: true
  attr :masked, :boolean, default: true
  attr :target, :any, required: true

  defp test_row(assigns) do
    assigns =
      assigns
      |> assign(:dom_id, "pipeline-test-#{assigns.test.id}")
      |> assign(:outcome, assigns.result && assigns.result.outcome)

    ~H"""
    <li id={@dom_id} class="py-3">
      <div class="flex flex-wrap items-center gap-2">
        <span class="font-medium text-sm text-gray-900 dark:text-gray-100">{@test.name}</span>
        <span class="font-mono text-xs text-gray-600 dark:text-gray-300 break-all">
          {input_method(@test)} {input_path(@test)}
        </span>
        <span :if={@test.enabled == false} class="rp-pill rp-pill-gray">disabled</span>
        <span
          id={"#{@dom_id}-outcome"}
          data-outcome={@outcome || "not_run"}
          class={["rp-pill", outcome_pill(@outcome)]}
        >
          {outcome_label(@outcome)}
        </span>
        <span :if={@running} class="text-xs text-gray-500 dark:text-gray-300">running…</span>
        <div class="ml-auto flex items-center gap-2">
          <button
            type="button"
            id={"#{@dom_id}-run"}
            phx-click="tests_run"
            phx-value-id={@test.id}
            phx-target={@target}
            disabled={@busy}
            class="rp-btn rp-btn-outline rp-btn-xs"
          >
            <.icon name="hero-play" class="w-3.5 h-3.5 mr-1" /> Run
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
            class="rp-btn rp-btn-warning rp-btn-xs"
          >
            Accept new result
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
            class="rp-btn rp-btn-danger-outline rp-btn-xs"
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

      <.result_detail :if={@result} dom_id={@dom_id} result={@result} masked={@masked} />
    </li>
    """
  end

  attr :dom_id, :string, required: true
  attr :result, :map, required: true
  attr :masked, :boolean, default: true

  defp result_detail(%{result: %{outcome: :failed}} = assigns) do
    ~H"""
    <table id={"#{@dom_id}-failures"} class="rp-table rp-table-compact text-xs mt-2">
      <thead>
        <tr>
          <th>Expectation</th>
          <th>Expected</th>
          <th>Actual</th>
          <th>Why</th>
        </tr>
      </thead>
      <tbody>
        <tr :for={failure <- List.wrap(@result.detail[:failed])}>
          <td>{humanize(failure[:type])}</td>
          <td class="font-mono break-all">
            {if @masked, do: DataMasker.mask_value(), else: shown(failure[:expected])}
          </td>
          <td class="font-mono break-all">
            {if @masked, do: DataMasker.mask_value(), else: shown(failure[:actual])}
          </td>
          <td>
            {if @masked,
              do: "The values are recorded traffic, masked for you.",
              else: failure[:reason] && to_string(failure[:reason])}
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  defp result_detail(%{result: %{outcome: :passed}} = assigns), do: ~H""

  defp result_detail(assigns) do
    ~H"""
    <p id={"#{@dom_id}-detail"} class="mt-2 text-xs text-gray-700 dark:text-gray-300">
      {describe(@result)}
    </p>
    """
  end

  # ── wording ────────────────────────────────────────────────────────────

  @doc "The words of an outcome, as the pill says it."
  def outcome_label(nil), do: "Not run"
  def outcome_label(:passed), do: "Passed"
  def outcome_label(:failed), do: "Failed"
  def outcome_label(:stopped_matching), do: "Stopped matching"
  def outcome_label(:answered_by_another), do: "Answered by another pipeline"
  def outcome_label(:disabled), do: "Pipeline disabled"
  def outcome_label(:error), do: "Error"

  # Stopped matching and answered by another are failures (spec scenarios
  # 5 and 6); a disabled pipeline is neither (P5).
  defp outcome_pill(outcome) when outcome in [:stopped_matching, :answered_by_another],
    do: StatusColours.status_pill(:failed)

  defp outcome_pill(nil), do: "rp-pill-gray"
  defp outcome_pill(outcome), do: StatusColours.status_pill(outcome)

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
