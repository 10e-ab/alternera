defmodule AlterneraWeb.RequestLive.NextStep do
  @moduledoc """
  Where a request is on its way, on its page: the numbered line of stages
  under the title (`line/1`) and the **Next step** card (`card/1`), both
  drawn from `Intakes.Steps.flow/2`, which the assistant is given in the
  same words.

  Every event sent is handled by `RequestLive.Show`, which checks who may.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.Components.StageLine

  import AlterneraWeb.RequestLive.Components,
    only: [day: 1, person_name: 2, tab_of: 1, tab_words: 1]

  alias Alternera.Intakes.Steps
  alias AlterneraWeb.Components.AskAssistant
  alias AlterneraWeb.Components.Disclosure
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.RequestLive.Builder
  alias AlterneraWeb.RequestLive.Changes
  alias AlterneraWeb.RequestLive.Drafts, as: DraftsSection
  alias AlterneraWeb.RequestLive.EstimateCard
  alias AlterneraWeb.RequestLive.Features
  alias AlterneraWeb.RequestLive.TestWord

  @names Steps.names()

  @doc "`Intakes.Steps.flow/2`."
  @spec flow(map(), map()) :: Steps.flow()
  defdelegate flow(request, facts), to: Steps

  # ---- The line under the title ---------------------------------------------

  attr :flow, :map, required: true, doc: "`Intakes.Steps.flow/2`"
  attr :request, :map, required: true

  @doc "The numbered line of the stages, or that the request was declined."
  def line(%{flow: %{at: :declined}} = assigns) do
    event =
      assigns.request.events
      |> List.wrap()
      |> Enum.filter(&(&1.kind == :status and &1.to_status == :declined))
      |> Enum.max_by(& &1.inserted_at, DateTime, fn -> nil end)

    assigns = assign(assigns, :event, event)

    ~H"""
    <p
      id="request-declined"
      class="mb-6 flex items-center gap-2 text-sm font-medium text-gray-900 dark:text-white"
    >
      <.icon name="hero-x-circle" class="h-5 w-5 shrink-0 text-gray-500 dark:text-gray-400" />
      <span>
        Declined{if @event,
          do: " by #{person_name(@event.actor, "the system")}, #{day(@event.inserted_at)}"}. It is not built.
      </span>
    </p>
    """
  end

  def line(assigns) do
    %{at: at, stages: stages} = assigns.flow

    assigns =
      assign(assigns,
        names: Enum.map(stages, &@names[&1]),
        index: if(at == :done, do: :done, else: Enum.find_index(stages, &(&1 == at)))
      )

    ~H"""
    <div id="request-stages" class="mb-6 max-w-3xl">
      <p :if={@flow.version} class="alternera-page-note mb-2" id="request-stages-version">
        Version {@flow.version}
      </p>
      <.stage_line label="Where this request is" names={@names} at={@index} />
    </div>
    """
  end

  # ---- The card -------------------------------------------------------------

  attr :flow, :map, required: true, doc: "`Intakes.Steps.flow/2`"
  attr :request, :map, required: true
  attr :missing, :list, required: true
  attr :tenant_query, :map, required: true
  attr :word, :map, required: true
  attr :drafts, :list, default: [], doc: "the drafts the request holds, `%{draft, pipeline}`"
  attr :view, :map, default: nil
  attr :spec, :map, default: nil
  attr :can_build, :boolean, required: true
  attr :release_control, :boolean, required: true
  attr :waiving, :boolean, required: true
  attr :asks, :list, required: true
  attr :estimate, :any, default: nil
  attr :can_accept_estimate, :boolean, default: false
  attr :asker, :boolean, default: false
  attr :tab, :string, default: nil, doc: "the section that is open"
  attr :news, :any, default: nil, doc: "`Changes.news/4`: what changed since the build"

  @doc "The Next step card: the stage's steps, the open one with its line and button."
  def card(%{flow: %{at: :declined}} = assigns), do: ~H""

  def card(assigns) do
    ~H"""
    <section
      class="alternera-card alternera-next-step"
      id="request-next-step"
      aria-labelledby="request-next-step-title"
    >
      <h4 id="request-next-step-title" class="flex items-baseline justify-between gap-2">
        <span>Next step</span>
        <span :if={@flow.at != :done} class="font-normal normal-case tracking-normal">
          {stage_words(@flow)}
        </span>
      </h4>
      <Changes.news :if={@news} news={@news} request={@request} />
      <p
        :if={@flow.at == :done}
        id="request-next-done"
        class="text-base font-semibold text-gray-900 dark:text-white"
      >
        Version {@request.build_number} is built. Nothing is left to do.
      </p>
      <% {past, steps} = fold(@flow.steps) %>
      <Disclosure.fold_row :if={past != []} id="request-steps-done" label={past_words(past)}>
        <ol class="space-y-1 text-sm text-gray-600 dark:text-gray-300">
          <li
            :for={step <- past}
            id={"request-step-#{step.id}"}
            data-done
            class="flex items-start justify-between gap-2"
          >
            <span class="min-w-0 break-words">
              {step.label}{if step.skipped?, do: " (skipped)"}
            </span>
            <.pass_over step={step} />
          </li>
        </ol>
      </Disclosure.fold_row>
      <ol :if={steps != []} class={["space-y-2", past != [] && "mt-3"]} id="request-steps">
        <li
          :for={step <- steps}
          id={"request-step-#{step.id}"}
          data-done={step.done?}
          data-mine={to_string(step.mine?)}
          aria-current={active?(@flow, step) && "step"}
          class="flex items-start gap-2 text-sm"
        >
          <span class={[
            "flex w-4 shrink-0 justify-center",
            active?(@flow, step) && "pt-1",
            !active?(@flow, step) && "pt-0.5"
          ]}>
            <.icon
              :if={step.done?}
              name={if step.skipped?, do: "hero-minus", else: "hero-check"}
              class="h-4 w-4 text-sky-600 dark:text-sky-400"
            />
            <.icon
              :if={active?(@flow, step)}
              name="hero-arrow-right"
              class="h-4 w-4 text-blue-600 dark:text-blue-400"
            />
            <span
              :if={!step.done? and !active?(@flow, step)}
              class="mt-1 h-2 w-2 rounded-full border border-gray-500 dark:border-gray-400"
              aria-hidden="true"
            />
          </span>
          <div class="min-w-0 grow">
            <span :if={step.done? and not step.skipped?} class="sr-only">Done:</span>
            <%= cond do %>
              <% active?(@flow, step) -> %>
                <div class="flex items-start justify-between gap-2">
                  <p
                    class="min-w-0 text-base font-semibold break-words text-gray-900 dark:text-white"
                    id="request-next-step-headline"
                  >
                    {step.label}
                  </p>
                  <.pass_over step={step} />
                </div>
                <.body {assigns} step={step} main={step.mine?} />
              <% not step.done? and step.mine? and match?({:go, _}, step.act) -> %>
                <button
                  type="button"
                  id={"request-step-#{step.id}-go"}
                  class="alternera-link-btn text-left"
                  phx-click="go_to_check"
                  phx-value-tab={elem(step.act, 1).tab}
                  phx-value-to={elem(step.act, 1).to}
                >
                  {step.label}
                </button>
              <% true -> %>
                <div class="flex items-start justify-between gap-2">
                  <span class="min-w-0 break-words text-gray-600 dark:text-gray-300">
                    {step.label}{if step.skipped?, do: " (skipped)"}
                  </span>
                  <.pass_over step={step} />
                </div>
                <p
                  :if={step == waits_for(@flow)}
                  class="mt-0.5 break-words text-gray-600 dark:text-gray-300"
                  id={"request-step-#{step.id}-text"}
                >
                  {step.text}
                </p>
                <%!-- Waiting for somebody takes days, so these are offered before their turn. --%>
                <.body
                  :if={not step.done? and step.mine? and (waits?(step.act) or further?(step))}
                  {assigns}
                  step={step}
                  main={false}
                />
            <% end %>
          </div>
        </li>
      </ol>
    </section>
    """
  end

  attr :step, :map, required: true

  # At the right of a step's line: go on without it, or take it back.
  defp pass_over(assigns) do
    ~H"""
    <button
      :if={@step.skip}
      type="button"
      id={"request-step-#{@step.id}-skip"}
      class="alternera-btn alternera-btn-xs alternera-btn-secondary shrink-0"
      phx-click="skip_step"
      phx-value-step={@step.id}
      phx-value-how={@step.skip}
      aria-label={if(@step.skip == :to, do: "Skip to #{@step.label}", else: "Skip #{@step.label}")}
    >
      {if @step.skip == :to, do: "Skip to this", else: "Skip"}
    </button>
    <button
      :if={@step.bring_back?}
      type="button"
      id={"request-step-#{@step.id}-back"}
      class="alternera-btn alternera-btn-xs alternera-btn-secondary shrink-0"
      phx-click="bring_back_step"
      phx-value-step={@step.id}
      aria-label={"Bring back #{@step.label}"}
    >
      Bring back
    </button>
    """
  end

  # The step that holds the request up, when it is somebody else's and the
  # reader has another one open: its line says who does it.
  defp waits_for(flow) do
    case Enum.find(flow.steps, &(not &1.done? and not &1.soft?)) do
      %{mine?: false, text: text} = step when is_binary(text) ->
        if active?(flow, step), do: nil, else: step

      _none_or_mine ->
        nil
    end
  end

  defp waits?({:yes, _ask}), do: true
  defp waits?(act), do: act == :estimate

  # A further flow's pipeline, which may be started while another is changed.
  defp further?(step), do: step.act == :start_pipeline and step.soft?

  # From three on, the steps behind the reader take one line.
  defp fold(steps) do
    case Enum.split_while(steps, & &1.done?) do
      {past, [_ | _] = rest} when length(past) >= 3 -> {past, rest}
      _few -> {[], steps}
    end
  end

  defp past_words(past) do
    case Enum.count(past, & &1.skipped?) do
      0 -> "#{length(past)} done"
      skipped when skipped == length(past) -> "#{skipped} skipped"
      skipped -> "#{length(past) - skipped} done, #{skipped} skipped"
    end
  end

  defp active?(flow, step), do: flow.active != nil and flow.active.id == step.id

  defp stage_words(flow) do
    index = Enum.find_index(flow.stages, &(&1 == flow.at)) + 1
    "#{index}. #{@names[flow.at]}"
  end

  defp prepare(:analyze),
    do: {"request-next-analyze", "Write the analysis", "plan", "request-analysis"}

  defp prepare(:plan), do: {"request-next-plan", "Write the plan", "plan", "request-plan-text"}
  defp prepare(:plan_tasks), do: {"request-next-plan-tasks", "Add tasks", "work", "request-work"}

  defp pipeline_prompt(request) do
    "Which pipeline should run the flows of request #{request.id} (#{request.title})? Read it " <>
      "with get_request, tell me which existing pipelines could do it, and ask me before you " <>
      "link one with link_request. If none fits, say so: I start a new one from the next step."
  end

  # The open step: its line, and its button (`main`: the reader's to press).
  defp body(assigns) do
    assigns =
      assign(
        assigns,
        :look,
        "alternera-btn alternera-btn-sm " <>
          if(assigns.main, do: "alternera-btn-primary", else: "alternera-btn-secondary")
      )

    ~H"""
    <p
      :if={@step.text}
      class="mt-0.5 break-words text-gray-700 dark:text-gray-200"
      id={"request-step-#{@step.id}-text"}
    >
      {@step.text}
    </p>
    <%= case @step.act do %>
      <% :missing -> %>
        <ul class="alternera-missing mt-1" id="request-missing">
          <li :for={field <- @missing}>
            {field["label"]}, in
            <button
              type="button"
              class="alternera-link-btn"
              phx-click="tab"
              phx-value-tab={tab_of(field)}
            >
              {tab_words(tab_of(field))}
            </button>
          </li>
        </ul>
        <% first = List.first(@missing) %>
        <button
          :if={@main}
          type="button"
          id="request-next-answer"
          class={[@look, "mt-2"]}
          phx-click="go_to_check"
          phx-value-tab={tab_of(first)}
          phx-value-to={answer_place(first)}
        >
          Answer the next one
        </button>
      <% act when act in [:analyze, :plan, :plan_tasks] -> %>
        <% {id, label, tab, to} = prepare(act) %>
        <div :if={@main} class="mt-2 flex flex-wrap gap-2">
          <button
            type="button"
            id={id}
            class={@look}
            phx-click="go_to_check"
            phx-value-tab={tab}
            phx-value-to={to}
          >
            {label}
          </button>
          <button
            :if={act == :plan_tasks}
            type="button"
            id="request-next-no-tasks"
            class="alternera-btn alternera-btn-sm alternera-btn-secondary"
            phx-click="no_tasks"
          >
            No tasks needed
          </button>
          <AskAssistant.button
            id="request-next-plan-ask"
            label="Ask the assistant"
            variant="secondary"
            size="small"
            text={Builder.plan_prompt(@request)}
          />
        </div>
      <% {:button, button} -> %>
        <button
          type="button"
          id={button.id}
          class={[@look, "mt-2"]}
          phx-click={button.event}
          disabled={button.disabled}
        >
          {button.label}
        </button>
      <% {:go, go} -> %>
        <button
          :if={@main}
          type="button"
          id={go.id}
          class={[@look, "mt-2"]}
          phx-click="go_to_check"
          phx-value-tab={go.tab}
          phx-value-to={go.to}
        >
          {go.label}
        </button>
        <%!-- With the plan open, its button is the review itself. --%>
      <% {:review, seen} -> %>
        <button
          :if={@main and @tab == "plan"}
          type="button"
          id="request-next-plan-right"
          class={[@look, "mt-2"]}
          phx-click="plan_right"
          phx-value-seen={seen}
        >
          The plan looks right
        </button>
        <button
          :if={@main and @tab != "plan"}
          type="button"
          id="request-next-plan"
          class={[@look, "mt-2"]}
          phx-click="go_to_check"
          phx-value-tab="plan"
          phx-value-to="request-plan-text"
        >
          Open the plan
        </button>
      <% {:yes, ask} -> %>
        <.owner_yes :if={@main or @step.mine?} ask={ask} look={@look} />
        <.waive
          :if={@can_build and waive_here?(@flow, @step, @asks)}
          waiving={@waiving}
        />
      <% :estimate -> %>
        <EstimateCard.next
          request={@request}
          asked={@estimate}
          builder={@can_build or @step.mine?}
          can_accept={@can_accept_estimate}
          is_requester={@asker}
          main={@main}
        />
      <% :start_pipeline -> %>
        <div class="mt-2 flex flex-wrap gap-2">
          <button
            type="button"
            id="request-next-start-pipeline"
            class={@look}
            phx-click="open_start_pipeline"
          >
            Start a pipeline
          </button>
          <AskAssistant.button
            :if={@main}
            id="request-next-start-pipeline-ask"
            label="Ask the assistant"
            variant="secondary"
            size="small"
            text={pipeline_prompt(@request)}
          />
        </div>
      <% {:create, pipelines} -> %>
        <DraftsSection.create_button :if={@main} pipelines={pipelines} look={@look} />
      <% {:open, request_id, entry} -> %>
        <.item_link
          :if={@main}
          id="request-next-draft-open"
          class={[@look, "mt-2"]}
          item={FlowComponents.workbench_key(entry.pipeline.id, nil, request_draft: request_id)}
        >
          Open the draft
        </.item_link>
      <% {:put_in, [%{behind: 0} = entry]} -> %>
        <button
          :if={@main}
          type="button"
          id="request-next-put-in"
          class={[@look, "mt-2"]}
          phx-click="put_draft_into_pipeline"
          phx-value-id={entry.draft.id}
          phx-value-read={FlowRequestDraft.read_mark(entry.draft, entry.alert_rules)}
          data-confirm={
            FlowRequestDraft.into_confirm(
              entry.pipeline.name,
              entry.draft,
              @release_control,
              entry.alert_rules
            )
          }
        >
          {FlowRequestDraft.into_label(@release_control)}
        </button>
      <% {:put_in, _drafts} -> %>
        <button
          :if={@main}
          type="button"
          id="request-next-drafts"
          class={[@look, "mt-2"]}
          phx-click="tab"
          phx-value-tab="draft"
        >
          Open Pipeline drafts
        </button>
      <% {:turn, turn} -> %>
        <TestWord.turn_body
          turn={turn}
          request={@request}
          view={@view}
          word={@word}
          drafts={@drafts}
          tenant_query={@tenant_query}
          main={@main}
        />
      <% :mark -> %>
        <Features.build_step
          :if={@main or @can_build}
          request={@request}
          view={@view}
          spec={@spec}
          can_build={@can_build}
          main={@main}
        />
      <% _none -> %>
    <% end %>
    """
  end

  defp answer_place(%{"type" => "long_text", "key" => key}), do: "request-prose-#{key}"
  defp answer_place(%{"key" => key}), do: "request-field-#{key}"

  attr :ask, :map, required: true
  attr :look, :string, required: true

  defp owner_yes(assigns) do
    ~H"""
    <div class="mt-2" id={"owner-#{@ask.system_id}"}>
      <button
        type="button"
        id={"ask-yes-#{@ask.system_id}"}
        class={@look}
        phx-click="ask_yes"
        phx-value-system={@ask.system_id}
      >
        Ask {@ask.decider}
      </button>
      <form
        id={"record-yes-#{@ask.system_id}"}
        data-keep-typed
        phx-submit="record_yes"
        class="mt-2 flex flex-wrap items-center gap-1"
      >
        <input type="hidden" name="system" value={@ask.system_id} />
        <input
          name="note"
          class="alternera-input-xs w-32"
          placeholder="Where they said it"
          aria-label={"Where #{@ask.decider} said yes"}
        />
        <button type="submit" class="alternera-link-btn">Record their yes</button>
      </form>
    </div>
    """
  end

  # Once, under the last missing yes, and only while none is required.
  defp waive_here?(flow, step, asks) do
    missing = Enum.filter(asks, &is_nil(&1.yes))
    last = List.last(missing)

    last != nil and not Enum.any?(missing, & &1.required) and
      step.id == "yes-#{last.system_id}" and flow.at == :approve
  end

  attr :waiving, :boolean, required: true

  defp waive(assigns) do
    ~H"""
    <button
      :if={not @waiving}
      type="button"
      id="open-waive"
      class="alternera-link-btn mt-2"
      phx-click="open_waive"
    >
      Approve without the yes…
    </button>
    <form :if={@waiving} id="waive-yes" data-keep-typed phx-submit="waive_yes" class="mt-2">
      <label for="waive-reason" class="block text-sm mb-1">Why it goes on without the yes</label>
      <textarea
        id="waive-reason"
        name="reason"
        rows="2"
        class="alternera-input-sm w-full"
        required
      ></textarea>
      <div class="flex items-center gap-2 mt-2">
        <button type="submit" class="alternera-btn alternera-btn-warning alternera-btn-xs">
          Approve; tell the owner
        </button>
        <button type="button" class="alternera-link-btn" phx-click="close_waive">Cancel</button>
      </div>
    </form>
    """
  end
end
