defmodule AlterneraWeb.PipelinesLive.FlowResults do
  @moduledoc """
  The results strip under a pipeline's canvas (`FlowComponents.flow_view/1`),
  on the flow page and in a Workbench tab: what the steps did, as a list
  beside the diagram that shows it.

  On **Configuration** it is the preview: the exchange it runs against and
  the response cache switches (`FlowFrame.preview_choice/1`), Inputs
  (`FlowFrame.inputs_button/1`), the status and time, how many steps changed
  the exchange, then the steps that ran and what the client gets. On
  **Tests** it is the run of the test shown: how it ended, Run again, the
  expectations that failed (`FlowTestsPanel.failures/1`), and every step,
  one that did not run said so.

  A row is a step of this pipeline, not of its wrappers or of the pipelines
  it calls; a click picks the step, as one on the diagram does. The outcomes
  and times are the diagram's (`FlowState.outcomes/1`, `FlowTimings`), handed
  over in `ctx`, so the two never disagree.

  Parallel and Text have the preview in a column of their own, and
  Executions its own bar, so the strip is not drawn there (`shown?/1`). The
  `FlowCanvas` hook folds it to its first row and remembers that in the
  browser.
  """

  use AlterneraWeb, :html

  alias AlterneraWeb.Components.BeforeAfterComponents
  alias AlterneraWeb.Components.HttpExchangeComponents
  alias AlterneraWeb.Components.PipelineExecutionComponents
  alias AlterneraWeb.PipelinesLive.FlowFrame
  alias AlterneraWeb.PipelinesLive.FlowParallel
  alias AlterneraWeb.PipelinesLive.FlowState
  alias AlterneraWeb.PipelinesLive.FlowStepChanges
  alias AlterneraWeb.PipelinesLive.FlowTestEditing
  alias AlterneraWeb.PipelinesLive.FlowTestFacts
  alias AlterneraWeb.PipelinesLive.FlowTests
  alias AlterneraWeb.PipelinesLive.FlowTestsPanel
  alias AlterneraWeb.PipelinesLive.TestsPanel

  @type row :: %{
          path: String.t(),
          id: String.t(),
          name: String.t() | nil,
          depth: non_neg_integer(),
          label: String.t() | nil,
          class: String.t() | nil,
          us: number() | nil,
          idle?: boolean()
        }

  @doc "Whether the strip is drawn under the canvas."
  @spec shown?(FlowState.t()) :: boolean()
  def shown?(%{details_tab: :configuration} = state),
    do: not FlowParallel.shown?(state) and state.preview != nil

  def shown?(%{details_tab: :tests} = state),
    do: FlowTestEditing.shown(state) != nil and FlowTestEditing.layout(state) == :canvas

  def shown?(_state), do: false

  @doc """
  Whether the strip lists what failed in the picked test's run, so that the
  test's panel does not. Not while a test is edited: the strip then has the
  steps of the editor's own run.
  """
  @spec failures?(FlowState.t()) :: boolean()
  def failures?(state),
    do: state.details_tab == :tests and shown?(state) and FlowTestEditing.editing(state) == nil

  attr :id, :string, required: true, doc: "the flow's DOM id"
  attr :state, :map, required: true
  attr :ctx, :map, required: true, doc: "the canvas's (`FlowComponents.flow_view/1`)"
  attr :target, :any, default: nil
  attr :current_user, :any, required: true

  def strip(%{state: %{details_tab: :tests}} = assigns) do
    state = assigns.state
    run = FlowTests.shown_run(state)
    editing? = FlowTestEditing.editing(state) != nil

    assigns =
      assign(assigns,
        run: run,
        name: FlowTestEditing.shown(state).draft["name"],
        running?: match?(%{running?: true}, state.tests),
        editing?: editing?,
        held: FlowTestFacts.held(run),
        rows: if(run, do: rows(state, assigns.ctx), else: [])
      )

    ~H"""
    <.frame id={@id} label="The test's run" body?={@run != nil}>
      <:head>
        <span class="text-xs font-semibold text-gray-900 dark:text-white">Run</span>
        <span class="min-w-0 truncate text-xs text-gray-700 dark:text-gray-200" title={@name}>
          {@name || "New test"}
        </span>
        <span
          id={"#{@id}-strip-outcome"}
          data-outcome={@run && @run.outcome}
          class={["alternera-pill", TestsPanel.outcome_pill(@run && @run.outcome)]}
        >
          {if @running? and is_nil(@run),
            do: "Running",
            else: TestsPanel.outcome_label(@run && @run.outcome)}
        </span>
        <.duration_text
          :if={@run && @run[:duration_us]}
          us={@run.duration_us}
          label="The whole run"
          class="text-xs tabular-nums text-gray-600 dark:text-gray-300"
        />
        <%!-- A test being edited runs from its own form, on what it holds. --%>
        <.alternera_button
          :if={not @editing?}
          id={"#{@id}-strip-run"}
          variant="secondary"
          size="xs"
          phx-click="flow_tests_run"
          phx-target={@target}
          title="Run the pipeline's tests again: nothing is stored"
          class="ml-auto"
          busy
        >
          Run again
        </.alternera_button>
      </:head>
      <:main :if={not @editing?}>
        <div class="alternera-flow-results-failures">
          <FlowTestsPanel.failures id={@id} flow={@state} target={@target} />
        </div>
        <p
          :if={@run.outcome == :passed}
          id={"#{@id}-strip-held"}
          class="text-xs text-gray-700 dark:text-gray-200"
        >
          {@held || "Every expectation held."}
        </p>
      </:main>
      <:side :if={@rows != []}>
        <.steps_table id={@id} rows={@rows} selected={@state.selected} target={@target} />
      </:side>
    </.frame>
    """
  end

  def strip(%{state: %{preview: %{}}} = assigns) do
    %{state: state, ctx: ctx} = assigns
    {idle, ran} = state |> rows(ctx) |> Enum.split_with(& &1.idle?)

    dry =
      case Map.get(state.preview, :dry) do
        {:ok, result} -> {:ok, FlowStepChanges.client_answer(result)}
        other -> other
      end

    assigns =
      assign(assigns,
        rows: ran,
        idle: length(idle),
        changed: changed(state),
        timings: ctx.timings,
        updating?: Map.get(state.preview, :updating?, false),
        dry: dry
      )

    ~H"""
    <.frame id={@id} label="Preview" body?={true} busy?={@updating?}>
      <:head>
        <FlowFrame.preview_choice
          id={@id}
          state={@state}
          target={@target}
          current_user={@current_user}
        />
        <FlowFrame.inputs_button id={@id} state={@state} target={@target} />
        <HttpExchangeComponents.status_badge
          :if={@timings && @timings.status}
          id={"#{@id}-strip-status"}
          status_code={@timings.status}
        />
        <span
          id={"#{@id}-strip-summary"}
          class="text-xs tabular-nums text-gray-600 dark:text-gray-300"
        >
          <span
            :if={@timings && @timings.response_us}
            title="Response time, as the exchange recorded it"
          >{format_us(@timings.response_us)} · </span>{changed_words(@changed)}
        </span>
        <span
          :if={@updating?}
          id={"#{@id}-strip-updating"}
          class="text-xs text-gray-500 dark:text-gray-400"
        >
          Updating…
        </span>
      </:head>
      <:main>
        <.steps_table id={@id} rows={@rows} selected={@state.selected} target={@target} />
        <p
          :if={@idle > 0}
          id={"#{@id}-strip-idle"}
          class="mt-1.5 text-xs text-gray-500 dark:text-gray-400"
        >
          {if @idle == 1, do: "1 step", else: "#{@idle} steps"} did not run.
        </p>
      </:main>
      <:side>
        <h3 class="alternera-flow-details-heading">
          {if @ctx.private?, do: "What the caller gets", else: "What the client gets"}
        </h3>
        <.answer id={@id} dry={@dry} />
      </:side>
    </.frame>
    """
  end

  # No exchange to run against: the row says how to get one.
  def strip(assigns) do
    ~H"""
    <.frame id={@id} label="Preview" body?={false}>
      <:head>
        <span class="text-xs font-semibold text-gray-900 dark:text-white">Preview</span>
        <span id={"#{@id}-strip-none"} class="text-xs text-gray-600 dark:text-gray-300">
          {if FlowState.new?(@state),
            do: "Connect an exchange in the pipeline's settings to see what the steps do to it.",
            else:
              "No exchange to preview against. Connect one in Executions, or send a request this pipeline matches."}
        </span>
      </:head>
    </.frame>
    """
  end

  # The strip's box: its row, and under it one or two columns, side by side
  # where the strip is wide enough (`.alternera-flow-results`).
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :body?, :boolean, required: true
  attr :busy?, :boolean, default: false
  slot :head, required: true
  slot :main
  slot :side

  defp frame(assigns) do
    ~H"""
    <section
      id={"#{@id}-strip"}
      class="alternera-flow-results"
      data-flow-results
      data-palette-section="Results"
      data-place-private
      aria-label={@label}
      aria-busy={to_string(@busy?)}
    >
      <div class="alternera-flow-results-head">
        <div class="flex min-w-0 flex-1 flex-wrap items-center gap-x-3 gap-y-1.5">
          {render_slot(@head)}
        </div>
        <button
          :if={@body?}
          type="button"
          id={"#{@id}-strip-toggle"}
          data-flow-results-toggle
          aria-expanded="true"
          aria-controls={"#{@id}-strip-body"}
          aria-label="Show the results"
          title="Fold or show the results"
          class="alternera-icon-btn shrink-0"
        >
          <.disclosure_chevron id={"#{@id}-strip-chevron"} open={true} spin={false} />
        </button>
      </div>
      <div :if={@body?} id={"#{@id}-strip-body"} class="alternera-flow-results-body">
        <div :if={@main != []}>{render_slot(@main)}</div>
        <div :if={@side != []}>{render_slot(@side)}</div>
      </div>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :selected, :map, default: nil
  attr :target, :any, default: nil

  defp steps_table(assigns) do
    ~H"""
    <table id={"#{@id}-strip-steps"} class="alternera-table alternera-table-compact text-xs">
      <thead>
        <tr>
          <th>Step</th>
          <th>Outcome</th>
          <th class="text-right">Time</th>
        </tr>
      </thead>
      <tbody>
        <tr
          :for={row <- @rows}
          id={"#{@id}-strip-row-#{String.replace(row.path, ["/", ":"], "-")}"}
          phx-click="select_node"
          phx-value-path={row.path}
          phx-target={@target}
          data-flow-opens-details={@id}
          aria-current={to_string(selected?(row, @selected))}
          class="alternera-flow-results-row"
        >
          <td class="max-w-0 w-3/5">
            <%!-- The button is the row's way in by keyboard. --%>
            <button
              type="button"
              phx-click="select_node"
              phx-value-path={row.path}
              phx-target={@target}
              title={Enum.join(Enum.reject([row.id, row.name], &is_nil/1), " · ")}
              style={"padding-left: #{row.depth * 0.875}rem"}
              class="block w-full truncate rounded text-left focus:outline-none focus-visible:ring-2 focus-visible:ring-blue-500"
            >
              <span class="font-mono">{row.id}</span><span
                :if={row.name}
                class="text-gray-500 dark:text-gray-400"
              > · {row.name}</span>
            </button>
          </td>
          <td class="whitespace-nowrap">
            <span :if={row.label} class={["alternera-pill", row.class]}>{row.label}</span>
          </td>
          <td class="whitespace-nowrap text-right tabular-nums">
            <span :if={row.us && row.us > 0}>{format_us(row.us)}</span>
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  attr :id, :string, required: true
  attr :dry, :any, required: true

  defp answer(%{dry: {:ok, %{} = answer}} = assigns) do
    assigns = assign(assigns, :answer, answer)

    ~H"""
    <div id={"#{@id}-strip-answer"} class="space-y-1 text-xs text-gray-700 dark:text-gray-200">
      <p class="font-mono">
        {Enum.join(Enum.reject([@answer.status, @answer.content_type], &is_nil/1), " · ")}
      </p>
      <p :if={@answer.error} class="break-words text-orange-700 dark:text-orange-300">
        {@answer.error}
      </p>
      <BeforeAfterComponents.body_pane
        :if={is_binary(@answer.body) and @answer.body != ""}
        id={"#{@id}-strip-answer-body"}
        side={:response}
        caption="Body"
        body={@answer.body}
        content_type={@answer.content_type}
      />
      <p :if={@answer.body == ""} class="text-gray-500 dark:text-gray-400">An empty body.</p>
      <p :if={is_nil(@answer.body)} class="text-gray-500 dark:text-gray-400">
        {if @answer.reason,
          do: "The body cannot be shown: #{@answer.reason}.",
          else: "The preview holds no body."}
      </p>
    </div>
    """
  end

  defp answer(%{dry: {:ok, nil}} = assigns) do
    ~H"""
    <p id={"#{@id}-strip-answer"} class="text-xs text-gray-500 dark:text-gray-400">
      The preview ended without an answer.
    </p>
    """
  end

  defp answer(%{dry: nil} = assigns) do
    ~H"""
    <p id={"#{@id}-strip-answer"} class="text-xs text-gray-500 dark:text-gray-400">
      The preview has not run yet.
    </p>
    """
  end

  defp answer(assigns) do
    ~H"""
    <p id={"#{@id}-strip-answer"} class="text-xs text-orange-700 dark:text-orange-300">
      The preview could not run. The Response end says why.
    </p>
    """
  end

  defp selected?(%{path: path}, %{path: path}), do: true
  defp selected?(%{path: path}, %{kind: :terminal, side: side}), do: path == to_string(side)
  defp selected?(_row, _selected), do: false

  # ── rows ───────────────────────────────────────────────────────────────

  # This pipeline's steps in the order they are drawn, each under what holds
  # it, then the Response end. None before anything ran.
  @spec rows(FlowState.t(), map()) :: [row()]
  defp rows(state, %{outcomes: {map, scopes}} = ctx) do
    if MapSet.member?(scopes, "") do
      sections = state.flow.sections ++ [state.flow.on_error]
      Enum.flat_map(sections, &node_rows(&1.nodes, 0, map, ctx)) ++ [response_row(ctx)]
    else
      []
    end
  end

  defp node_rows(nodes, depth, map, ctx) do
    Enum.flat_map(nodes, fn node ->
      inside = Enum.flat_map(node.lanes, &node_rows(&1.nodes, depth + 1, map, ctx))
      [node_row(node, depth, Map.get(map, node.path), inside, ctx) | inside]
    end)
  end

  defp node_row(node, depth, outcome, inside, ctx) do
    base = %{path: node.path, id: node.id, name: node.name, depth: depth, us: nil, idle?: false}

    cond do
      # A dry run reports no outcome of the step the response comes from.
      node.pivot? and (is_nil(outcome) or outcome.outcome != "skipped") ->
        Map.merge(base, pivot_facts(node, ctx))

      outcome != nil ->
        Map.merge(base, %{
          label: outcome.label,
          class: PipelineExecutionComponents.outcome_class(outcome.outcome),
          us: outcome.time_us,
          idle?: outcome.outcome == "skipped"
        })

      # A Try, or another container that reports nothing itself, whose
      # steps ran.
      Enum.any?(inside, &(not &1.idle?)) ->
        Map.merge(base, %{label: nil, class: nil})

      true ->
        Map.merge(base, not_run())
    end
  end

  defp not_run, do: %{label: "did not run", class: "alternera-pill-gray", idle?: true}

  # Tests: the test's mock of it. The preview: whose answer it stands on.
  defp pivot_facts(node, %{view: :tests} = ctx) do
    case ctx.test_facts |> Map.get(node.path, []) |> Enum.find(&(&1.kind == :mock)) do
      %{text: text} -> %{label: text, class: "alternera-pill-gray"}
      nil -> %{label: nil, class: nil}
    end
  end

  defp pivot_facts(_node, %{upstream_state: state}) when state in ["answered", "no_upstream"],
    do: not_run()

  defp pivot_facts(_node, %{upstream_state: "called"}),
    do: %{label: "called now", class: "alternera-pill-sky"}

  defp pivot_facts(_node, %{timings: %{upstream_us: us}}),
    do: %{label: "recorded", class: "alternera-pill-gray", us: us}

  defp pivot_facts(_node, _ctx), do: %{label: nil, class: nil}

  defp response_row(ctx) do
    base = %{path: "response", id: "Response", name: nil, depth: 0, idle?: false, us: nil}

    case ctx do
      %{view: :tests, test_result: %{outcome: outcome} = run} ->
        Map.merge(base, %{
          label: TestsPanel.outcome_label(outcome),
          class: TestsPanel.outcome_pill(outcome),
          us: run[:duration_us]
        })

      %{timings: %{status: status} = timings} when is_integer(status) ->
        Map.merge(base, %{
          label: to_string(status),
          class: "alternera-pill-gray",
          us: timings.response_us
        })

      _none ->
        Map.merge(base, %{label: nil, class: nil})
    end
  end

  # A failed step's rows hold its error, which changed nothing.
  defp changed(state) do
    state
    |> FlowState.canvas_changes()
    |> Enum.count(fn {_path, rows} -> Enum.any?(rows, &(&1.label != "Failed")) end)
  end

  defp changed_words(0), do: "no step changed the exchange"
  defp changed_words(1), do: "1 step changed the exchange"
  defp changed_words(n), do: "#{n} steps changed the exchange"
end
