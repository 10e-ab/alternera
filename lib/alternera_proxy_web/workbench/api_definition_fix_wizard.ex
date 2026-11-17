defmodule AlterneraProxyWeb.Workbench.ApiDefinitionFixWizard do
  @moduledoc """
  The Fix drifts wizard of an API definition's Drift sub-tab
  (`Workbench.ApiDefinitionItem`): the fixes `ApiDefinitions.DriftFix`
  offers for the saved side's report, one operation at a time, each
  drifting fact with a choice between changing the definition, changing
  the pipeline and leaving it; then a summary of what the chosen fixes
  change, checked by `Mcp.DriftFixes.check/3`, and Apply, which saves them
  with `Mcp.DriftFixes.save/4`.

  As `PipelinesLive.RenameWizard`, it is plain state and a function
  component rather than a LiveComponent: the item keeps the wizard in its
  state (`fix`), which the Workbench holds, so leaving the sub-tab or the
  tab and coming back finds it where it was. The functions here are pure
  transitions; the item runs the check and the save (`start_async`, as
  both run the pipelines' tests and take seconds) and hands their outcome
  back (`checked/2`, `saved/2`, `failed/2`).

  The state holds no closure and no stored struct: `open/2` keeps of each
  fix only its id, side, title, detail and what it leaves to be done by
  hand (`manual`, listed under the option and again in the summary), and of each fact what the
  report shows. The choices are option ids, which `DriftFix` makes from
  the operation, the fact and the side, so they still name the same fix in
  the fresh report `DriftFixes` reads at the check and at the save; a fix
  no longer offered then is skipped with its reason, shown in the summary.
  Each choice starts at the suggested side, or at Leave it when
  `DriftFix` suggests none.

  `seen` is what the wizard read: the definition's `updated_at` and each
  of the steps' pipelines' (the endpoint and the rest of its chain), given
  to the save as `expected_updated_at` and `pipelines_updated_at`, so a
  write made elsewhere since the wizard opened refuses the save instead of
  being overwritten.
  """

  use AlterneraProxyWeb, :html

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions.DriftFix
  alias AlterneraProxyWeb.Components.AskAssistant
  alias AlterneraProxyWeb.Components.VersionDiff
  alias AlterneraProxyWeb.DiffHelper
  alias AlterneraProxyWeb.Workbench.ApiDefinitionItem

  @skip "skip"

  @typedoc "The wizard's state; the item holds nil when it is closed."
  @type t :: %{
          stage: :review | :checking | :summary | :saving | :done,
          steps: [map()],
          index: non_neg_integer(),
          choices: %{String.t() => String.t()},
          check: nil | {:ok, map()} | {:error, String.t()},
          result: nil | map(),
          error: nil | String.t(),
          seen: %{definition: DateTime.t() | nil, pipelines: %{String.t() => DateTime.t()}},
          definition_name: String.t()
        }

  # ---- Opening ------------------------------------------------------------------

  @doc """
  The wizard for `report` (`Drift.report/2` of `definition`, the saved
  side): one step per operation with a drifting fact, in the report's
  order. Nil when no fact has a fix to choose.
  """
  @spec open(map(), map()) :: t() | nil
  def open(definition, report) do
    items = DriftFix.suggest(definition, report)

    if Enum.any?(items, &(&1.options != [])) do
      by_operation = Enum.group_by(items, & &1.operation)

      rows =
        Enum.filter(report.operations, &Map.has_key?(by_operation, &1.operation.key))

      steps = Enum.map(rows, &step(&1, Map.fetch!(by_operation, &1.operation.key)))

      %{
        stage: :review,
        steps: steps,
        index: 0,
        choices: Map.new(Enum.flat_map(steps, & &1.items), &{&1.key, first_choice(&1)}),
        check: nil,
        result: nil,
        error: nil,
        seen: %{definition: definition.updated_at, pipelines: seen_pipelines(rows)},
        # For the questions Ask the assistant puts in its box.
        definition_name: definition.name
      }
    end
  end

  @doc "How many drifting facts of `report` have a fix to choose (0 on the live side)."
  @spec fixable_count(map(), map()) :: non_neg_integer()
  def fixable_count(definition, report),
    do: definition |> DriftFix.suggest(report) |> Enum.count(&(&1.options != []))

  defp step(row, items) do
    facts = Map.new(row.facts, &{&1.fact, &1})

    %{
      operation: row.operation.key,
      method: row.operation.method,
      path: row.operation.path,
      endpoint: Map.take(row.link.endpoint, [:id, :name]),
      items: Enum.map(items, &plain_item(&1, Map.get(facts, &1.fact, %{})))
    }
  end

  defp plain_item(item, fact) do
    %{
      key: item_key(item.operation, item.fact),
      fact: item.fact,
      label: item.label,
      status: Map.get(fact, :status),
      definition: Map.get(fact, :definition),
      pipeline: Map.get(fact, :pipeline),
      note: Map.get(fact, :note),
      options: Enum.map(item.options, &Map.take(&1, [:id, :side, :title, :detail, :manual])),
      suggested: item.suggested,
      reason: item.reason
    }
  end

  defp item_key(operation, fact), do: "#{operation}|#{fact}"

  defp first_choice(%{suggested: side, options: options}) when not is_nil(side) do
    case Enum.find(options, &(&1.side == side)) do
      nil -> @skip
      option -> option.id
    end
  end

  defp first_choice(_item), do: @skip

  # The pipelines the steps' fixes may write, as the report read them.
  defp seen_pipelines(rows) do
    for row <- rows,
        pipeline <- [row.link.endpoint | row.link.chain],
        is_map(pipeline),
        Map.get(pipeline, :updated_at),
        into: %{},
        do: {to_string(pipeline.id), pipeline.updated_at}
  end

  # ---- Choices -------------------------------------------------------------------

  @doc "The chosen option ids: every choice but Leave it."
  @spec chosen_ids(t()) :: [String.t()]
  def chosen_ids(wizard) do
    for step <- wizard.steps,
        item <- step.items,
        id = Map.get(wizard.choices, item.key, @skip),
        id != @skip,
        do: id
  end

  @doc "How many fixes are chosen, in all or in `step`."
  @spec chosen_count(t()) :: non_neg_integer()
  def chosen_count(wizard), do: length(chosen_ids(wizard))

  @spec chosen_count(t(), map()) :: non_neg_integer()
  def chosen_count(wizard, step),
    do: Enum.count(step.items, &(Map.get(wizard.choices, &1.key, @skip) != @skip))

  @doc """
  `choice` (an option id of item `key`, or `"skip"`) chosen; anything else,
  or a choice outside the steps, leaves the wizard as it is (logged).
  """
  @spec choose(t(), String.t(), String.t()) :: t()
  def choose(%{stage: :review} = wizard, key, choice) do
    item = Enum.find_value(wizard.steps, &Enum.find(&1.items, fn item -> item.key == key end))

    if item && (choice == @skip or Enum.any?(item.options, &(&1.id == choice))) do
      %{wizard | choices: Map.put(wizard.choices, key, choice), error: nil}
    else
      Logger.warning("Fix drifts wizard: no choice #{inspect(choice)} for #{inspect(key)}")
      wizard
    end
  end

  def choose(wizard, _key, _choice), do: wizard

  # ---- Moving ----------------------------------------------------------------------

  @doc "Step `index`, kept within the steps; back on the steps from the summary."
  @spec go(t(), integer()) :: t()
  def go(%{stage: stage} = wizard, index) when stage in [:review, :summary] do
    %{
      wizard
      | stage: :review,
        index: index |> max(0) |> min(length(wizard.steps) - 1),
        check: nil,
        error: nil
    }
  end

  def go(wizard, _index), do: wizard

  @spec previous(t()) :: t()
  def previous(wizard), do: go(wizard, wizard.index - 1)

  @doc "The next step; `:review` after the last one, where the host reviews."
  @spec next(t()) :: t() | :review
  def next(%{stage: :review, index: index, steps: steps}) when index + 1 >= length(steps),
    do: :review

  def next(wizard), do: go(wizard, wizard.index + 1)

  @doc "Back on the steps from the summary, at the step it left."
  @spec back(t()) :: t()
  def back(wizard), do: go(wizard, wizard.index)

  # ---- Check and save --------------------------------------------------------------

  @doc "The check running: nothing chosen goes straight to a summary that changes nothing."
  @spec checking(t()) :: t()
  def checking(%{stage: :review} = wizard) do
    case chosen_ids(wizard) do
      [] -> %{wizard | stage: :summary, check: nil, error: nil}
      _ids -> %{wizard | stage: :checking, check: nil, error: nil}
    end
  end

  def checking(wizard), do: wizard

  @doc """
  The check's outcome (`DriftFixes.check/3`): the summary with what the
  chosen fixes change, or with why they could not be checked.
  """
  @spec checked(t(), {:ok, map()} | {:error, String.t()}) :: t()
  def checked(%{stage: :checking} = wizard, {:ok, check}) do
    kept = %{
      plan: Map.take(check.plan, [:applied, :skipped]),
      definition: check.definition,
      pipelines: check.pipelines,
      # Each changed pipeline's text before and after, for the review's
      # diff with context.
      pipeline_texts: Map.get(check, :pipeline_texts, %{})
    }

    %{wizard | stage: :summary, check: {:ok, kept}, error: nil}
  end

  def checked(%{stage: :checking} = wizard, {:error, message}),
    do: %{wizard | stage: :summary, check: {:error, message}, error: nil}

  def checked(wizard, _outcome), do: wizard

  @doc "The save running."
  @spec saving(t()) :: t()
  def saving(%{stage: :summary} = wizard), do: %{wizard | stage: :saving, error: nil}
  def saving(wizard), do: wizard

  @doc "The save's result (`DriftFixes.save/4`): the done stage."
  @spec saved(t(), map()) :: t()
  def saved(wizard, result) do
    %{
      wizard
      | stage: :done,
        error: nil,
        result: %{applied: result.applied, skipped: result.skipped}
    }
  end

  @doc "A refused or failed save, or a check that did not finish: the summary with `message`."
  @spec failed(t(), String.t()) :: t()
  def failed(wizard, message), do: %{wizard | stage: :summary, error: message}

  @doc """
  A check or save whose outcome cannot come back (the tab was left while
  it ran, and its component with it): back where it started, saying so.
  """
  @spec interrupted(t()) :: t()
  def interrupted(%{stage: :checking} = wizard),
    do: %{
      wizard
      | stage: :review,
        error: "The check stopped when the tab was left; review the changes again."
    }

  def interrupted(%{stage: :saving} = wizard),
    do:
      failed(
        wizard,
        "The tab was left while the fixes were being saved, so whether they were is not " <>
          "known here. Cancel and read the report again before applying anything."
      )

  def interrupted(wizard), do: wizard

  @doc "Whether a check or a save is running."
  @spec busy?(t() | nil) :: boolean()
  def busy?(%{stage: stage}), do: stage in [:checking, :saving]
  def busy?(_wizard), do: false

  # ---- Template helpers --------------------------------------------------------------

  # Ask the assistant's questions: what the wizard leaves, with the
  # definition, the operation and the pipeline named, so the assistant can
  # find them with its tools; it makes the change with its own review and
  # save, apart from Apply.
  defp unfixable_question(wizard, step, item) do
    "API definition #{definition_name(wizard)}, #{step.method} #{step.path}: the " <>
      "#{item.label} fact drifts against pipeline #{step.endpoint.name}, and the Fix " <>
      "drifts wizard cannot fix it (#{item.reason}). Look at the definition and the " <>
      "pipeline, explain what differs, and propose a fix."
  end

  defp manual_question(wizard, step, option) do
    "API definition #{definition_name(wizard)}, #{step.method} #{step.path}: I am applying " <>
      "the Fix drifts fix \"#{option.title}\". It leaves this to do by hand: " <>
      Enum.join(option.manual, " ") <>
      " Once it is applied, propose that change."
  end

  defp definition_name(wizard), do: Map.get(wizard, :definition_name) || "(this one)"

  defp option_label(:definition), do: "Change the definition"
  defp option_label(:pipeline), do: "Change the pipeline"

  defp chosen_option(wizard, item) do
    id = Map.get(wizard.choices, item.key, @skip)
    Enum.find(item.options, &(&1.id == id))
  end

  # The chosen fixes, by operation: `[{step, [option]}]`.
  defp chosen_by_step(wizard) do
    for step <- wizard.steps,
        options = Enum.flat_map(step.items, &List.wrap(chosen_option(wizard, &1))),
        options != [],
        do: {step, options}
  end

  defp check_ok(%{check: {:ok, check}}), do: check
  defp check_ok(_wizard), do: nil

  defp tests_fail?(%{pipelines: %{tests_passed: false}}), do: true
  defp tests_fail?(_check), do: false

  defp changed_pipelines(%{pipelines: %{pipelines: rows}}), do: Enum.filter(rows, & &1.changed)
  defp changed_pipelines(_check), do: []

  defp plural(count, noun, nouns \\ nil)
  defp plural(1, noun, _nouns), do: "1 #{noun}"
  defp plural(count, noun, nouns), do: "#{count} #{nouns || noun <> "s"}"

  # ---- Component ------------------------------------------------------------------------

  attr :wizard, :map, required: true
  attr :dom_prefix, :string, required: true
  attr :myself, :any, required: true

  @doc "The wizard: a step, the summary, or what was applied."
  def wizard(assigns) do
    assigns =
      assign(assigns,
        id: assigns.dom_prefix <> "api-definition-fix",
        busy?: busy?(assigns.wizard),
        chosen: chosen_count(assigns.wizard)
      )

    ~H"""
    <div id={@id} class="space-y-3">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div class="flex items-baseline gap-3">
          <h3 class="text-sm font-semibold text-gray-900 dark:text-white">Fix drifts</h3>
          <span id={@id <> "-position"} class="text-xs text-gray-500 dark:text-gray-300">
            <%= if @wizard.stage == :review do %>
              Operation {@wizard.index + 1} of {length(@wizard.steps)}
            <% else %>
              Review
            <% end %>
          </span>
        </div>
        <button
          :if={@wizard.stage != :done}
          type="button"
          id={@id <> "-cancel"}
          phx-click="fix_close"
          phx-target={@myself}
          disabled={@wizard.stage == :saving}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          Cancel
        </button>
      </div>

      <div
        :if={@wizard.stage in [:review, :checking]}
        id={@id <> "-steps"}
        class="flex flex-wrap gap-1"
      >
        <button
          :for={{step, index} <- Enum.with_index(@wizard.steps)}
          type="button"
          id={@id <> "-goto-#{index}"}
          phx-click="fix_goto"
          phx-value-index={index}
          phx-target={@myself}
          disabled={@busy?}
          aria-current={if(index == @wizard.index, do: "step")}
          class={[
            "flex items-center gap-1 rounded border px-1.5 py-0.5 text-xs",
            if(index == @wizard.index,
              do: "border-blue-500 bg-white dark:bg-gray-900 text-gray-900 dark:text-white",
              else:
                "border-gray-200 dark:border-gray-700 text-gray-600 dark:text-gray-300 hover:border-gray-400"
            )
          ]}
        >
          <span class="font-mono font-semibold">{step.method}</span>
          <span class="font-mono truncate max-w-48">{step.path}</span>
          <span class="tabular-nums text-gray-500 dark:text-gray-400">
            {chosen_count(@wizard, step)}/{length(step.items)}
          </span>
        </button>
      </div>

      <.callout :if={@wizard.error} id={@id <> "-error"} kind={:error} size={:sm}>
        {@wizard.error}
      </.callout>

      <%= case @wizard.stage do %>
        <% stage when stage in [:review, :checking] -> %>
          <.fix_step
            wizard={@wizard}
            step={Enum.at(@wizard.steps, @wizard.index)}
            id={@id}
            busy?={@busy?}
            chosen={@chosen}
            myself={@myself}
          />
        <% stage when stage in [:summary, :saving] -> %>
          <.summary wizard={@wizard} id={@id} busy?={@busy?} chosen={@chosen} myself={@myself} />
        <% :done -> %>
          <.done wizard={@wizard} id={@id} myself={@myself} />
      <% end %>
    </div>
    """
  end

  attr :wizard, :map, required: true
  attr :step, :map, required: true
  attr :id, :string, required: true
  attr :busy?, :boolean, required: true
  attr :chosen, :integer, required: true
  attr :myself, :any, required: true

  defp fix_step(assigns) do
    assigns = assign(assigns, last?: assigns.wizard.index + 1 >= length(assigns.wizard.steps))

    ~H"""
    <div id={@id <> "-step"} data-operation={@step.operation} class="space-y-2">
      <div class="flex flex-wrap items-center gap-2">
        <.alternera_badge
          color={ApiDefinitionItem.method_colour(@step.method)}
          class="font-mono w-16 justify-center shrink-0"
        >
          {@step.method}
        </.alternera_badge>
        <span class="font-mono text-gray-900 dark:text-white">{@step.path}</span>
        <span class="text-xs text-gray-500 dark:text-gray-300">
          pipeline
          <button
            type="button"
            id={@id <> "-pipeline"}
            phx-click="open_pipeline"
            phx-value-id={@step.endpoint.id}
            phx-target={@myself}
            class="text-blue-700 dark:text-blue-300 hover:underline"
          >
            {@step.endpoint.name}
          </button>
        </span>
      </div>

      <div
        :for={{item, index} <- Enum.with_index(@step.items)}
        id={@id <> "-item-#{index}"}
        data-fact={item.fact}
        class="alternera-card p-3 space-y-2 text-xs"
      >
        <div class="flex flex-wrap items-center gap-2">
          <span class="text-sm font-medium text-gray-900 dark:text-white">{item.label}</span>
          <.alternera_badge
            :if={item.status}
            color={ApiDefinitionItem.status_colour(item.status)}
            class="whitespace-nowrap"
          >
            {ApiDefinitionItem.status_label(item.status)}
          </.alternera_badge>
        </div>
        <div class="grid gap-3 sm:grid-cols-2">
          <div class="min-w-0">
            <div class="text-gray-500 dark:text-gray-300">Definition</div>
            <ApiDefinitionItem.fact_value value={item.definition} />
          </div>
          <div class="min-w-0">
            <div class="text-gray-500 dark:text-gray-300">Pipeline</div>
            <ApiDefinitionItem.fact_value value={item.pipeline} />
            <ApiDefinitionItem.fact_note note={item.note} />
          </div>
        </div>

        <%= if item.options == [] do %>
          <.callout id={@id <> "-item-#{index}-none"} kind={:info} size={:sm}>
            <:title>Not fixed here</:title>
            The wizard cannot fix this fact: {item.reason}.
            <div class="mt-2">
              <AskAssistant.button
                id={@id <> "-item-#{index}-ask"}
                text={unfixable_question(@wizard, @step, item)}
              />
            </div>
          </.callout>
        <% else %>
          <%!-- One row per fix, each with what it does, so the rows read as
          the answers to a question rather than as buttons (`alternera-choice`
          in app.css; the choice is the row's aria-checked). --%>
          <div class="space-y-1.5">
            <p id={@id <> "-item-#{index}-question"} class="text-gray-600 dark:text-gray-300">
              Fix this fact by
            </p>
            <div
              id={@id <> "-item-#{index}-choice"}
              role="radiogroup"
              aria-labelledby={@id <> "-item-#{index}-question"}
              class="grid gap-1.5"
            >
              <button
                :for={option <- item.options}
                type="button"
                id={@id <> "-item-#{index}-#{option.side}"}
                role="radio"
                aria-checked={to_string(Map.get(@wizard.choices, item.key) == option.id)}
                phx-click="fix_choose"
                phx-value-item={item.key}
                phx-value-choice={option.id}
                phx-target={@myself}
                disabled={@busy?}
                class="alternera-choice"
              >
                <span class="alternera-choice-mark" aria-hidden="true"></span>
                <span class="min-w-0">
                  <span class="flex flex-wrap items-center gap-1.5">
                    <span class="font-medium text-gray-900 dark:text-white">
                      {option_label(option.side)}
                    </span>
                    <.alternera_badge
                      :if={item.suggested == option.side}
                      color="sky"
                      variant="small"
                    >
                      suggested
                    </.alternera_badge>
                  </span>
                  <span class="block text-gray-700 dark:text-gray-200">{option.title}</span>
                  <span :if={option.detail} class="block text-gray-500 dark:text-gray-400">
                    {option.detail}
                  </span>
                  <.manual_steps
                    steps={Map.get(option, :manual, [])}
                    id={@id <> "-item-#{index}-#{option.side}-manual"}
                  />
                </span>
              </button>
              <button
                type="button"
                id={@id <> "-item-#{index}-skip"}
                role="radio"
                aria-checked={to_string(Map.get(@wizard.choices, item.key) == "skip")}
                phx-click="fix_choose"
                phx-value-item={item.key}
                phx-value-choice="skip"
                phx-target={@myself}
                disabled={@busy?}
                class="alternera-choice"
              >
                <span class="alternera-choice-mark" aria-hidden="true"></span>
                <span class="min-w-0">
                  <span class="block font-medium text-gray-900 dark:text-white">Leave it</span>
                  <span class="block text-gray-500 dark:text-gray-400">
                    Nothing changes for this fact; it stays in the report.
                  </span>
                </span>
              </button>
            </div>
          </div>
        <% end %>
      </div>

      <p
        :if={@busy?}
        id={@id <> "-checking"}
        class="flex items-center gap-2 text-gray-600 dark:text-gray-300"
      >
        <.icon name="hero-arrow-path" class="w-4 h-4 animate-spin" />
        Checking the changes and running the pipelines' tests…
      </p>

      <div class="flex flex-wrap items-center gap-2">
        <button
          type="button"
          id={@id <> "-previous"}
          phx-click="fix_previous"
          phx-target={@myself}
          disabled={@busy? or @wizard.index == 0}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          Previous
        </button>
        <button
          :if={not @last?}
          type="button"
          id={@id <> "-next"}
          phx-click="fix_next"
          phx-target={@myself}
          disabled={@busy?}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          Next
        </button>
        <button
          type="button"
          id={@id <> "-review"}
          phx-click="fix_review"
          phx-target={@myself}
          disabled={@busy?}
          class="alternera-btn alternera-btn-primary alternera-btn-xs"
        >
          Review {plural(@chosen, "change")}
        </button>
      </div>
    </div>
    """
  end

  attr :wizard, :map, required: true
  attr :id, :string, required: true
  attr :busy?, :boolean, required: true
  attr :chosen, :integer, required: true
  attr :myself, :any, required: true

  defp summary(assigns) do
    check = check_ok(assigns.wizard)

    assigns =
      assign(assigns,
        check: check,
        by_step: chosen_by_step(assigns.wizard),
        tests_fail?: tests_fail?(check),
        changed: changed_pipelines(check)
      )

    ~H"""
    <div id={@id <> "-summary"} class="space-y-3 text-xs">
      <%= if @chosen == 0 do %>
        <p id={@id <> "-nothing"} class="text-sm text-gray-600 dark:text-gray-300">
          No fix is chosen: nothing will change.
        </p>
      <% else %>
        <div class="alternera-card p-3 space-y-2">
          <h4 class="text-sm font-medium text-gray-900 dark:text-white">
            {plural(@chosen, "chosen fix", "chosen fixes")}
          </h4>
          <div :for={{{step, options}, step_index} <- Enum.with_index(@by_step)} class="space-y-0.5">
            <div class="flex items-center gap-2">
              <span class="font-mono font-semibold text-gray-700 dark:text-gray-200">
                {step.method}
              </span>
              <span class="font-mono text-gray-900 dark:text-white">{step.path}</span>
            </div>
            <ul class="list-disc pl-5 text-gray-700 dark:text-gray-300">
              <li :for={{option, n} <- Enum.with_index(options)}>
                {option.title}
                <.manual_steps steps={Map.get(option, :manual, [])} />
                <AskAssistant.button
                  :if={Map.get(option, :manual, []) != []}
                  id={@id <> "-ask-#{step_index}-#{n}"}
                  text={manual_question(@wizard, step, option)}
                  label="Ask the assistant to do this after Apply"
                  class="mt-1"
                />
              </li>
            </ul>
          </div>
        </div>
      <% end %>

      <.callout
        :if={match?({:error, _message}, @wizard.check)}
        id={@id <> "-check-error"}
        kind={:error}
        size={:sm}
      >
        The changes could not be checked: {elem(@wizard.check, 1)}
      </.callout>

      <%= if @check do %>
        <.callout
          :if={@check.plan.skipped != []}
          id={@id <> "-skipped"}
          kind={:warning}
          size={:sm}
        >
          Not applied:
          <ul class="list-disc pl-5">
            <li :for={skip <- @check.plan.skipped}>
              <span class="font-mono">{skip.id}</span>: {skip.reason}
            </li>
          </ul>
        </.callout>

        <div :if={@check.definition} id={@id <> "-definition-diff"} class="space-y-1">
          <h4 class="text-sm font-medium text-gray-900 dark:text-white">The definition</h4>
          <.diff from={@check.definition.before} to={@check.definition.after} />
        </div>

        <div
          :for={{row, index} <- Enum.with_index(@changed)}
          id={@id <> "-pipeline-diff-#{index}"}
          class="space-y-1"
        >
          <h4 class="text-sm font-medium text-gray-900 dark:text-white">
            Pipeline {row.pipeline}
          </h4>
          <ul
            :if={Map.get(row, :warnings, []) != []}
            class="list-disc pl-5 text-gray-600 dark:text-gray-300"
          >
            <li :for={warning <- row.warnings}>{warning}</li>
          </ul>
          <.diff texts={Map.get(@check.pipeline_texts, to_string(row.pipeline_id))} />
        </div>

        <%= cond do %>
          <% @tests_fail? -> %>
            <.callout id={@id <> "-tests-failing"} kind={:warning} size={:sm}>
              Tests fail with these changes:
              <ul class="list-disc pl-5">
                <li :for={test <- Map.get(@check.pipelines, :failing_tests, [])}>
                  {test.name} ({test.pipeline}): {test.outcome}
                </li>
              </ul>
            </.callout>
          <% is_map(@check.pipelines) and is_integer(Map.get(@check.pipelines, :tests_run)) -> %>
            <p id={@id <> "-tests-passed"} class="text-gray-600 dark:text-gray-300">
              {if @check.pipelines.tests_run == 0,
                do: "No tests cover these pipelines.",
                else: "#{plural(@check.pipelines.tests_run, "test")} passed."}
            </p>
          <% true -> %>
        <% end %>
      <% end %>

      <p
        :if={@wizard.stage == :saving}
        id={@id <> "-saving"}
        class="flex items-center gap-2 text-gray-600 dark:text-gray-300"
      >
        <.icon name="hero-arrow-path" class="w-4 h-4 animate-spin" /> Saving…
      </p>

      <div class="flex flex-wrap items-center gap-2">
        <button
          type="button"
          id={@id <> "-back"}
          phx-click="fix_back"
          phx-target={@myself}
          disabled={@busy?}
          class="alternera-btn alternera-btn-secondary alternera-btn-xs"
        >
          Back
        </button>
        <%= if @check do %>
          <button
            :if={not @tests_fail?}
            type="button"
            id={@id <> "-apply"}
            phx-click="fix_apply"
            phx-target={@myself}
            disabled={@busy?}
            class="alternera-btn alternera-btn-primary alternera-btn-xs"
          >
            Apply
          </button>
          <button
            :if={@tests_fail?}
            type="button"
            id={@id <> "-apply"}
            phx-click="fix_apply"
            phx-value-force_tests="true"
            phx-target={@myself}
            disabled={@busy?}
            class="alternera-btn alternera-btn-warning alternera-btn-xs"
          >
            Apply anyway
          </button>
        <% end %>
      </div>
    </div>
    """
  end

  # What a fix leaves to be done by hand, set apart from what it does: the
  # callout's look written out (it sits in a button, where a callout's
  # block markup cannot go), with an amber stripe.
  attr :steps, :list, required: true
  attr :id, :string, default: nil

  defp manual_steps(assigns) do
    ~H"""
    <span
      :if={@steps != []}
      id={@id}
      class="mt-1.5 block border border-gray-200 border-l-4 border-l-amber-500 bg-white py-1 pl-2 pr-2 dark:border-gray-700 dark:bg-gray-900/60"
    >
      <span class="flex items-center gap-1 font-medium text-gray-900 dark:text-white">
        <.icon name="hero-wrench-screwdriver" class="h-3.5 w-3.5 text-amber-600 dark:text-amber-400" />
        Not done by this fix: do it by hand afterwards
      </span>
      <span :for={step <- @steps} class="block text-gray-700 dark:text-gray-300">{step}</span>
    </span>
    """
  end

  # The whole text before and after, drawn as the version history draws a
  # change: both sides' line numbers and three lines of context around each
  # change (`DiffHelper.numbered_diff/2`, `VersionDiff.diff_lines/1`).
  attr :from, :string, default: nil
  attr :to, :string, default: nil
  attr :texts, :map, default: nil

  defp diff(%{texts: %{before: before, after: later}} = assigns) do
    assigns
    |> assign(:texts, nil)
    |> assign(:from, before)
    |> assign(:to, later)
    |> diff()
  end

  defp diff(assigns) do
    ~H"""
    <div class="alternera-card max-h-96 overflow-auto p-1">
      <VersionDiff.diff_lines lines={DiffHelper.numbered_diff(@from || "", @to || "")} />
    </div>
    """
  end

  attr :wizard, :map, required: true
  attr :id, :string, required: true
  attr :myself, :any, required: true

  defp done(assigns) do
    ~H"""
    <div id={@id <> "-done"} class="space-y-3 text-xs">
      <.callout id={@id <> "-applied"} kind={:success} size={:sm}>
        {plural(length(@wizard.result.applied), "fix", "fixes")} applied.
      </.callout>
      <.callout
        :if={@wizard.result.skipped != []}
        id={@id <> "-done-skipped"}
        kind={:warning}
        size={:sm}
      >
        Not applied:
        <ul class="list-disc pl-5">
          <li :for={skip <- @wizard.result.skipped}>
            <span class="font-mono">{skip.id}</span>: {skip.reason}
          </li>
        </ul>
      </.callout>
      <button
        type="button"
        id={@id <> "-close"}
        phx-click="fix_close"
        phx-target={@myself}
        class="alternera-btn alternera-btn-primary alternera-btn-xs"
      >
        Close
      </button>
    </div>
    """
  end
end
