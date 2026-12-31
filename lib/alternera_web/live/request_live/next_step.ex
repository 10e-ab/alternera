defmodule AlterneraWeb.RequestLive.NextStep do
  @moduledoc """
  Where a request is on its way, on its page: its stages as blocks in the
  status card (`line/1`), the **Next step** card beside it (`card/1`) and,
  once that has scrolled away, the step in the top bar (`bar/1`), all
  drawn from `Intakes.Steps.flow/2`, which the assistant is given in the
  same words.

  Every event sent is handled by `RequestLive.Show`, which checks who may.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.RequestLive.Components,
    only: [day: 1, person_name: 2, tab_of: 1, tab_words: 1]

  alias Alternera.Intakes.GoingLive
  alias Alternera.Intakes.Steps
  alias Alternera.Intakes.Submissions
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
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents

  @names Steps.names()

  @doc "`Intakes.Steps.flow/2`."
  @spec flow(map(), map()) :: Steps.flow()
  defdelegate flow(request, facts), to: Steps

  @doc "Whether the reader is asked if what was built works: the two answers are theirs to give."
  @spec asks_whether_it_works?(Steps.flow()) :: boolean()
  def asks_whether_it_works?(flow),
    do: Enum.any?(flow.steps, &(&1.act == :confirm and not &1.done?))

  # ---- The stages, in the status card ---------------------------------------

  attr :flow, :map, required: true, doc: "`Intakes.Steps.flow/2`"
  attr :request, :map, required: true
  attr :asker, :string, required: true, doc: "the requester's name"
  attr :release_control, :boolean, required: true

  @doc "The stages, each with a few words on it, or that the request was declined."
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
      class="flex items-center gap-2 text-sm font-medium text-gray-900 dark:text-white"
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
    index = if at == :done, do: length(stages), else: Enum.find_index(stages, &(&1 == at))

    blocks =
      for {stage, i} <- Enum.with_index(stages) do
        state =
          cond do
            i < index or live_already?(stage, assigns.flow) -> :done
            i == index -> :current
            true -> :later
          end

        %{name: @names[stage], state: state, note: note(stage, state, assigns)}
      end

    assigns = assign(assigns, :blocks, blocks)

    ~H"""
    <ol id="request-stages" class="alternera-stage-blocks" aria-label="Where this request is">
      <li
        :for={block <- @blocks}
        data-stage={block.state}
        aria-current={block.state == :current && "step"}
      >
        <b>
          <.icon :if={block.state == :done} name="hero-check" class="h-3.5 w-3.5 shrink-0" />
          <span :if={block.state == :done} class="sr-only">Behind you:</span>
          {block.name}
        </b>
        <small :if={block.note}>{block.note}</small>
      </li>
    </ol>
    """
  end

  # Activated before anyone confirmed it.
  defp live_already?(:live, %{going: %{state: :live}}), do: true
  defp live_already?(_stage, _flow), do: false

  # The few words under a stage's name.
  defp note(:describe, :done, %{request: request}), do: moved(request, :submitted, "Submitted")
  defp note(:approve, :done, %{request: request}), do: moved(request, :approved, "Approved")
  defp note(:build, :done, %{request: request}), do: moved(request, :built, "Built")

  defp note(:build, :current, %{flow: %{sent_back: %{} = event}}),
    do: "Back from #{person_name(event.actor, "the requester")}, #{day(event.inserted_at)}"

  defp note(:build, :current, %{flow: %{version: version}}) when is_integer(version),
    do: "Version #{version}"

  defp note(:confirm, :done, %{request: request}) do
    with %{"name" => name, "at" => at} <- Submissions.confirmed(request),
         do: "#{name}, #{day(at)}"
  end

  defp note(:confirm, :current, assigns) do
    case assigns.flow.going do
      %{state: state, tried_in: [first | _]} when state != :live ->
        "#{assigns.asker} tries it in #{first.name}"

      _nowhere ->
        "#{assigns.asker} tries it"
    end
  end

  defp note(:confirm, :later, %{asker: asker}), do: "#{asker} tries it"

  defp note(:live, _state, %{flow: %{going: %{state: :live, release: %{} = release}}}),
    do: "With #{GoingLive.name(release)}, #{day(release.activated_at)}"

  defp note(:live, :current, %{flow: %{going: %{state: :ready, release: release}}}),
    do: "Waits for #{GoingLive.name(release)}"

  defp note(:live, state, %{release_control: true}) when state != :done, do: "With a release"
  defp note(_stage, _state, _assigns), do: nil

  # "Built 31 Dec", of the last move there.
  defp moved(request, status, word) do
    request.events
    |> List.wrap()
    |> Enum.filter(&(&1.kind == :status and &1.to_status == status))
    |> Enum.max_by(& &1.inserted_at, DateTime, fn -> nil end)
    |> case do
      nil -> nil
      event -> "#{word} #{day(event.inserted_at)}"
    end
  end

  # ---- In the top bar -------------------------------------------------------

  attr :flow, :map, required: true, doc: "`Intakes.Steps.flow/2`"
  attr :tenant_query, :map, required: true

  @doc """
  The open step in the page's top bar, shown once its card has scrolled away
  (the `NextStepBar` hook). It has the step's own button where that is one
  press or a way somewhere; for the others, a way back to the card.
  """
  def bar(%{flow: %{active: nil}} = assigns), do: ~H""

  def bar(assigns) do
    assigns = assign(assigns, :step, assigns.flow.active)

    ~H"""
    <div
      id="request-bar-next"
      class="alternera-bar-next"
      phx-hook="NextStepBar"
      data-card="request-next-step"
      data-palette-exclude
    >
      <p class="min-w-0 max-w-md truncate" title={@step.label}>
        <span class="alternera-bar-next-stage">Next, {stage_words(@flow)}:</span>
        <b>{@step.label}</b>
      </p>
      <%= case @step.mine? && @step.act do %>
        <% :confirm -> %>
          <button
            type="button"
            id="request-bar-not-working"
            class="alternera-btn alternera-btn-sm alternera-btn-secondary"
            phx-click="open_send_back"
            phx-value-from="bar"
          >
            It doesn't work
          </button>
          <button
            type="button"
            id="request-bar-confirm"
            class="alternera-btn alternera-btn-sm alternera-btn-primary"
            phx-click="confirm"
          >
            Works as asked
          </button>
        <% {:releases, label} -> %>
          <.link
            id="request-bar-releases"
            class="alternera-btn alternera-btn-sm alternera-btn-primary"
            navigate={releases_path(@tenant_query)}
          >
            {label}
          </.link>
        <% {:go, go} -> %>
          <button
            type="button"
            id="request-bar-go"
            class="alternera-btn alternera-btn-sm alternera-btn-primary"
            phx-click="go_to_check"
            phx-value-tab={go.tab}
            phx-value-to={go.to}
          >
            {go.label}
          </button>
        <% {:put_in, _drafts} -> %>
          <button
            type="button"
            id="request-bar-drafts"
            class="alternera-btn alternera-btn-sm alternera-btn-primary"
            phx-click="tab"
            phx-value-tab="draft"
          >
            Open Pipeline drafts
          </button>
        <% _other -> %>
          <button
            type="button"
            id="request-bar-show"
            class="alternera-btn alternera-btn-sm alternera-btn-secondary"
            phx-click="show_next_step"
          >
            Show the step
          </button>
      <% end %>
    </div>
    """
  end

  defp releases_path(tenant_query),
    do: SystemsComponents.href(tenant_query, "/pipelines", %{"pipelines_tab" => "releases"})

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
  attr :sending_back, :map, default: nil, doc: "the box of It doesn't work: `%{text, error}`"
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
      data-over={@flow.at == :done}
      aria-labelledby="request-next-step-title"
    >
      <h4 id="request-next-step-title" class="flex items-baseline justify-between gap-2">
        <span>Next step</span>
        <span :if={@flow.at != :done} class="font-normal normal-case tracking-normal">
          {stage_words(@flow)}
        </span>
      </h4>
      <Changes.news :if={@news} news={@news} request={@request} />
      <.they_said :if={@flow.sent_back} event={@flow.sent_back} />
      <p
        :if={@flow.at == :done}
        id="request-next-done"
        class="flex items-start gap-2 text-base font-semibold text-gray-900 dark:text-white"
      >
        <.icon name="hero-check" class="mt-1 h-4 w-4 shrink-0 text-sky-600 dark:text-sky-400" />
        <span>
          Version {@request.build_number} is {if @flow.going, do: "live", else: "built"}. Nothing is left to do.
        </span>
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
      <% :confirm -> %>
        <.answers :if={@sending_back == nil} look={@look} />
        <.send_back :if={@sending_back} box={@sending_back} />
      <% {:releases, label} -> %>
        <.link
          id="request-next-releases"
          class={[@look, "mt-2"]}
          navigate={releases_path(@tenant_query)}
        >
          {label}
        </.link>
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

  attr :look, :string, required: true

  # The requester's two answers.
  defp answers(assigns) do
    ~H"""
    <div class="mt-2 flex flex-wrap gap-2">
      <button type="button" id="request-confirm" class={@look} phx-click="confirm">
        Works as asked
      </button>
      <button
        type="button"
        id="request-not-working"
        class="alternera-btn alternera-btn-sm alternera-btn-secondary"
        phx-click="open_send_back"
      >
        It doesn't work
      </button>
    </div>
    """
  end

  attr :box, :map, required: true

  # In their place once it doesn't work: what doesn't, sent from here or
  # taken along to the Conversation's editor.
  defp send_back(assigns) do
    ~H"""
    <form
      id="request-send-back"
      class="mt-2"
      phx-change="send_back_typed"
      phx-submit="send_back"
    >
      <label for="request-send-back-text" class="mb-1 block text-sm font-semibold">
        What doesn't work, or what should change?
      </label>
      <textarea
        id="request-send-back-text"
        name="text"
        rows="4"
        class="alternera-input-sm w-full"
        placeholder="What you tried, what happened and what you expected"
        phx-debounce="300"
        phx-mounted={JS.focus()}
        aria-invalid={@box.error && "true"}
        aria-describedby={@box.error && "request-send-back-error"}
      >{Phoenix.HTML.Form.normalize_value("textarea", @box.text)}</textarea>
      <p
        :if={@box.error}
        id="request-send-back-error"
        role="alert"
        class="mt-1 text-sm font-semibold text-gray-900 dark:text-white"
      >
        {@box.error}
      </p>
      <div class="mt-2 flex flex-wrap gap-2">
        <button
          type="submit"
          id="request-send-back-send"
          class="alternera-btn alternera-btn-sm alternera-btn-primary"
        >
          Send back to Build
        </button>
        <button
          type="button"
          id="request-send-back-close"
          class="alternera-btn alternera-btn-sm alternera-btn-secondary"
          phx-click={JS.push("close_send_back")}
        >
          Cancel
        </button>
      </div>
      <div class="mt-3 border-t border-gray-200 pt-3 dark:border-gray-700">
        <button
          type="submit"
          name="to"
          value="conversation"
          id="request-send-back-open"
          class="alternera-btn alternera-btn-sm alternera-btn-secondary"
        >
          Open in Conversation
        </button>
        <p class="mt-1 text-xs text-gray-600 dark:text-gray-300">
          For tables, lists and bold text. What you wrote comes along.
        </p>
      </div>
    </form>
    """
  end

  attr :event, :map, required: true

  # What the request was sent back with, while it is built again.
  defp they_said(assigns) do
    ~H"""
    <div class="alternera-they-said" id="request-sent-back">
      <small>
        {person_name(@event.actor, "The requester")}, {day(@event.inserted_at)}: version {@event.details[
          "sent_back"
        ]} doesn't work
      </small>
      <q>{plain(@event.note)}</q>
      <button
        type="button"
        id="request-sent-back-open"
        class="alternera-link-btn"
        phx-click="open_sent_back"
      >
        Read it in the conversation
      </button>
    </div>
    """
  end

  # Markdown's first lines as a sentence: without its marks.
  defp plain(text) do
    (text || "")
    |> String.replace(~r/^\s*\|?[\s:|-]*-{2,}[\s:|-]*$/m, "")
    |> String.replace(~r/^\s*(?:#+|>|[-*+]|\d+\.)\s+/m, "")
    |> String.replace(~r/\[([^\]]*)\]\([^)]*\)/, "\\1")
    |> String.replace(~r/(\*\*|__|`|\*)(?=\S)(.+?)(?<=\S)\1/, "\\2")
    |> String.replace("|", " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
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
