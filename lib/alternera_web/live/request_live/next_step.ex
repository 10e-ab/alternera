defmodule AlterneraWeb.RequestLive.NextStep do
  @moduledoc """
  Where a request is on its way, on its page: the numbered line of stages
  under the title (`line/1`) and the **Next step** card (`card/1`), both
  drawn from `flow/2`.

  The stages are Describe, Approve, Build, Go live and Confirm; Confirm is
  left out when the requester builds the request themselves. The status
  gives the stage, except that a request in progress is at Go live once
  nothing in Build is left. A change after a build puts a built request
  back at Build, for the next version.

  The card lists the steps of the stage, ticked as they are done, and
  opens one: the reader's own first open step, else the first open one
  with who it waits for. Only that step has a primary button. A step that
  does not apply is not listed. A `soft` step (the tasks, what a rebuild
  still has to bring up to date) stops nothing, so it opens only when the
  reader has no other.

  Every event sent is handled by `RequestLive.Show`, which checks who may.
  """

  use AlterneraWeb, :html

  import AlterneraWeb.Components.StageLine

  import AlterneraWeb.RequestLive.Components,
    only: [day: 1, person_name: 2, tab_of: 1, tab_words: 1]

  alias Alternera.Intakes.Submissions
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelinesLive.FlowRequestDraft
  alias AlterneraWeb.RequestLive.Builder
  alias AlterneraWeb.RequestLive.Changes
  alias AlterneraWeb.RequestLive.Drafts, as: DraftsSection
  alias AlterneraWeb.RequestLive.EstimateCard
  alias AlterneraWeb.RequestLive.Features
  alias AlterneraWeb.RequestLive.TestWord

  @names %{
    describe: "Describe",
    approve: "Approve",
    build: "Build",
    live: "Go live",
    confirm: "Confirm"
  }

  @anyone "A tenant admin or a developer"

  @type step :: %{
          id: String.t(),
          label: String.t(),
          done?: boolean(),
          mine?: boolean(),
          soft?: boolean(),
          text: String.t() | nil,
          act: term()
        }

  @type flow :: %{
          stages: [atom()],
          at: atom() | :done | :declined,
          steps: [step()],
          active: step() | nil,
          version: pos_integer() | nil
        }

  @doc """
  The request's stages, the one it is `at` (`:done` once nothing is left,
  `:declined`), that stage's steps for the reader, the one that is open
  (`active`), and the `version` being built when it is not the first.

  `facts`: `missing`, `can_build`, `user`, `submittable`, `same_person`,
  `sections` (`Builder.asked_sections/2`), `asks`, `approvable`,
  `estimate` (`EstimateCard.asked/2`), `can_accept_estimate`, `drafts`,
  `start` (`Intakes.Drafts.start/2`), `release_control`, `view` (the
  scenario changes), `word` (`TestWord.reader/3`), `tasks`, `links`,
  `versions`, `can_confirm`.
  """
  @spec flow(map(), map()) :: flow()
  def flow(request, facts) do
    me = facts.user.id
    asker? = request.requester_id == me

    facts =
      Map.merge(facts, %{
        asker?: asker?,
        builds?: facts.can_build and request.assignee_id in [nil, me],
        builder: builder_name(request, me),
        asker: person_name(request.requester, "the requester"),
        rebuild?: rebuild?(request, facts)
      })

    {at, steps} = at(request, facts)

    %{
      stages:
        [:describe, :approve, :build, :live] ++ if(facts.same_person, do: [], else: [:confirm]),
      at: at,
      steps: steps,
      active: active(steps),
      version:
        if(request.build_number > 0 and at in [:build, :live], do: request.build_number + 1)
    }
  end

  defp active(steps) do
    open = Enum.reject(steps, & &1.done?)

    Enum.find(open, &(&1.mine? and not &1.soft?)) || Enum.find(open, & &1.mine?) ||
      Enum.find(open, &(not &1.soft?)) || List.first(open)
  end

  # Who builds it, for a sentence about somebody else.
  defp builder_name(%{assignee_id: id}, me) when id in [nil, me], do: @anyone
  defp builder_name(request, _me), do: person_name(request.assignee, "The builder")

  defp rebuild?(%{status: :built} = request, facts) do
    request.build_number > 0 and
      (request.version > (request.built_version || request.version) or
         Changes.behind(request, facts.links) != [])
  end

  defp rebuild?(_request, _facts), do: false

  # ---- The stage and its steps ---------------------------------------------

  defp at(%{status: :draft} = request, facts), do: {:describe, describe(request, facts)}
  defp at(%{status: :submitted} = request, facts), do: {:approve, approve(request, facts)}
  defp at(%{status: :approved} = request, facts), do: {:build, build(request, facts)}
  defp at(%{status: :declined}, _facts), do: {:declined, []}

  defp at(%{status: :in_progress} = request, facts) do
    build = build(request, facts)

    if Enum.all?(build, &(&1.done? or &1.soft?)),
      do: {:live, live(request, facts) ++ Enum.reject(build, & &1.done?)},
      else: {:build, build}
  end

  defp at(%{status: :built} = request, %{rebuild?: true} = facts),
    do: {:build, confirm(request, facts, true) ++ build(request, facts)}

  defp at(%{status: :built} = request, facts) do
    steps = confirm(request, facts, false)
    if Enum.all?(steps, & &1.done?), do: {:done, steps}, else: {:confirm, steps}
  end

  defp describe(request, facts) do
    writes? = facts.submittable
    done? = facts.missing == []

    [
      step("answer", "Answer the questions", done?,
        mine?: writes?,
        text: if(not writes?, do: "#{capital(facts.asker)} answers them."),
        act: :missing
      ),
      step("submit", "Submit the request", false,
        mine?: writes? and done?,
        text: submit_text(request, facts),
        act: if(done?, do: button("submit-request", "Submit", "submit"))
      )
    ]
  end

  defp submit_text(_request, %{submittable: false} = facts),
    do: "#{capital(facts.asker)} submits it."

  defp submit_text(_request, %{builds?: true}), do: "Then you approve it and start building."
  defp submit_text(_request, facts), do: "#{facts.builder} then checks it."

  defp approve(request, facts) do
    lines = Builder.checklist(request, facts.asks, facts.sections)
    line = fn id -> Enum.find(lines, &(elem(&1, 0) == id)) end
    go = fn id -> Builder.check_target(id, request, facts.sections) end
    mine? = facts.can_build or request.assignee_id == facts.user.id

    checks = for id <- ~w(sections questions), found = line.(id), do: found
    open_check = Enum.find(checks, &(not elem(&1, 1)))

    check =
      if checks != [],
        do: [
          step("check", "Check the request", open_check == nil,
            mine?: mine?,
            text:
              cond do
                open_check == nil -> nil
                not mine? -> "#{facts.builder} reads it, and asks you if something is unclear."
                elem(open_check, 0) == "questions" -> "A question waits for an answer."
                true -> elem(open_check, 2) <> "."
              end,
            act: open_check && go_to("request-next-check", "Check it", go.(elem(open_check, 0)))
          )
        ],
        else: []

    flows? = elem(line.("flows"), 1)

    flows = [
      step("flows", "Write down the flows", flows?,
        mine?: mine?,
        text:
          if(mine?, do: "Which system sends what to which.", else: "#{facts.builder} does this."),
        act: go_to("request-next-flows", "Open Landscape", go.("flows"))
      )
    ]

    yeses =
      for ask <- facts.asks do
        step("yes-#{ask.system_id}", "#{ask.decider}'s yes for #{ask.system}", ask.yes != nil,
          mine?: mine?,
          text:
            if(ask.required,
              do: "#{ask.system} takes no approval without it.",
              else: "They decide about #{ask.system}."
            ),
          act: {:yes, ask}
        )
      end

    before = check ++ flows ++ estimate(request, facts, false) ++ yeses
    ready? = Enum.all?(before, & &1.done?)
    refused = match?({:error, _}, facts.approvable) && elem(facts.approvable, 1)

    before ++
      [
        step("approve", "Approve the request", false,
          mine?: ready? and facts.can_build,
          text:
            cond do
              ready? and is_binary(refused) -> refused
              facts.can_build -> "It's complete. Building starts after this."
              true -> "#{facts.builder} approves it."
            end,
          act:
            if(ready? and facts.can_build,
              do: button("request-approve", "Approve", "approve", disabled: is_binary(refused))
            )
        )
      ]
  end

  # An estimate the requester asked for. It holds up the approval; once
  # that is given it stops nothing.
  defp estimate(_request, %{estimate: nil}, _soft?), do: []

  defp estimate(request, facts, soft?) do
    accepted? = match?({:accepted, _}, facts.estimate)
    give? = facts.estimate == :missing
    builder? = facts.can_build or request.assignee_id == facts.user.id
    accepts? = facts.can_accept_estimate and (facts.asker? or not builder?)

    [
      step("estimate", if(give?, do: "Give an estimate", else: "Accept the estimate"), accepted?,
        mine?: if(give?, do: builder?, else: accepts?),
        soft?: soft? and not (accepts? and not give?),
        act: :estimate
      )
    ]
  end

  defp build(request, facts) do
    started? = request.status == :in_progress
    next = request.build_number + 1

    start =
      step(
        "start",
        if(next > 1, do: "Start version #{next}", else: "Start building"),
        started?,
        mine?: facts.builds?,
        text:
          cond do
            not facts.builds? -> "#{facts.builder} starts it."
            next > 1 -> "It brings what was built up to date."
            true -> "It's approved. Say that the work begins."
          end,
        act:
          facts.can_build &&
            button(
              "request-start-building",
              if(next > 1, do: "Start version #{next}", else: "Start building"),
              "start_building"
            )
      )

    [start] ++
      draft_steps(request, facts, started?) ++
      test_steps(request, facts, started?) ++
      estimate(request, facts, true) ++
      left(request, facts, started?)
  end

  # The pipeline's draft: created, then changed. One saved since the work
  # started without a draft, or put in already, is changed.
  defp draft_steps(request, facts, started?) do
    mine? = started? and facts.builds?
    untouched = Enum.find(facts.drafts, &(&1.draft.save_number == 0))
    waits = "#{facts.builder} does this."

    case {facts.drafts, facts.start} do
      {[], :changed} ->
        [step("change", "Change the pipeline", true)]

      {[], {:start, pipelines}} ->
        proven? = started? and TestWord.all_proven?(facts.view)

        [
          step("draft", DraftsSection.create_words(pipelines), proven?,
            mine?: mine?,
            text:
              if(mine?,
                do: "You change and test a copy. The pipeline stays as it is.",
                else: waits
              ),
            act: {:create, pipelines}
          ),
          step("change", "Change the draft", proven?)
        ]

      {[], _none} ->
        []

      {drafts, _start} ->
        [
          step("draft", "Create a draft", true),
          step("change", "Change the draft", untouched == nil,
            mine?: mine?,
            text: if(mine?, do: untouched && untouched.pipeline.name, else: waits),
            act: {:open, request.id, untouched || hd(drafts)}
          )
        ]
    end
  end

  # What the scenarios' tests wait for, under the rule on tests.
  defp test_steps(request, facts, started?) do
    if TestWord.tells?(request, facts.view) do
      turns = Map.new(TestWord.turns(request, facts.view, facts.word), &{&1.what, &1})
      write = turns[:write]
      agree = turns[:agree]
      pass = turns[:failing] || turns[:run] || turns[:off]
      # Before the start only a person's word is asked for.
      mine = &(&1 != nil and &1.mine? and started?)

      asked =
        for {what, label} <- [question: "Answer the open questions"], turn = turns[what] do
          step("question", label, false, mine?: turn.mine?, text: turn.text, act: {:turn, turn})
        end

      placed =
        if turn = turns[:place],
          do: [
            step("place", "Place the scenarios under features", false,
              mine?: mine.(turn),
              text: turn.text,
              act: {:turn, turn}
            )
          ],
          else: []

      tests =
        if turns[:any],
          do: [
            step("write", "Write the tests", write == nil,
              mine?: mine.(write),
              text: write && write.text,
              act: write && {:turn, write}
            ),
            step("agree", "Agree that the tests are right", agree == nil and write == nil,
              mine?: agree != nil and agree.mine?,
              text: agree && agree.text,
              act: agree && {:turn, agree}
            ),
            step("pass", "Make the tests pass", TestWord.all_proven?(facts.view),
              mine?: mine.(pass),
              text: pass && pass.text,
              act: pass && {:turn, pass}
            )
          ],
          else: []

      asked ++ placed ++ tests
    else
      []
    end
  end

  # What is left that stops nothing: open tasks, and on a rebuild what was
  # built against an older version.
  defp left(_request, _facts, false), do: []

  defp left(request, facts, true) do
    open = Enum.reject(facts.tasks, &(&1.state == :done))
    behind = if request.build_number > 0, do: Changes.behind(request, facts.links), else: []

    tasks =
      if facts.tasks != [],
        do: [
          step("tasks", "Do the tasks", open == [],
            mine?: facts.builds?,
            soft?: true,
            text: "#{length(open)} of #{length(facts.tasks)} left.",
            act: go_to("request-next-tasks", "Show the tasks", {"work", ""})
          )
        ],
        else: []

    links =
      if behind != [],
        do: [
          step("behind", "Bring the rest up to date", false,
            mine?: facts.builds?,
            soft?: true,
            text:
              "#{length(behind)} of #{length(facts.links)} things built still need the changes.",
            act: go_to("request-next-behind", "Show what is left", {"result", ""})
          )
        ],
        else: []

    tasks ++ links
  end

  defp live(request, facts) do
    next = request.build_number + 1

    put_in =
      if facts.drafts != [] or facts.start == :changed,
        do: [
          step(
            "live",
            if(facts.drafts == [] or facts.release_control,
              do: "Save the draft into the pipeline",
              else: "Make the draft live"
            ),
            facts.drafts == [],
            mine?: facts.builds?,
            text:
              cond do
                not facts.builds? -> "#{facts.builder} does this."
                facts.release_control -> "Traffic gets it with the next release."
                true -> "Traffic runs the change at once."
              end,
            act: {:put_in, facts.drafts}
          )
        ],
        else: []

    put_in ++
      [
        step("mark", "Mark version #{next} as built", false,
          mine?: facts.builds? and facts.drafts == [],
          text: if(not facts.builds?, do: "#{facts.builder} does this."),
          act: if(facts.drafts == [], do: :mark)
        )
      ]
  end

  defp confirm(_request, %{same_person: true}, _rebuild?), do: []

  defp confirm(request, facts, rebuild?) do
    confirmed = Submissions.confirmed(request)

    [
      step("confirm", "Confirm that version #{request.build_number} works", confirmed != nil,
        mine?: facts.can_confirm and facts.asker?,
        soft?: rebuild?,
        text:
          if(facts.asker?,
            do: "Does it work as asked?",
            else: "#{capital(facts.asker)} does this."
          ),
        act: facts.can_confirm && button("request-confirm", "Works as asked", "confirm")
      )
    ]
  end

  defp step(id, label, done?, opts \\ []) do
    %{
      id: id,
      label: label,
      done?: done?,
      mine?: opts[:mine?] || false,
      soft?: opts[:soft?] || false,
      text: opts[:text],
      act: opts[:act] || nil
    }
  end

  defp button(id, label, event, opts \\ []),
    do: {:button, %{id: id, label: label, event: event, disabled: opts[:disabled] || false}}

  defp go_to(_id, _label, nil), do: nil
  defp go_to(id, label, {tab, to}), do: {:go, %{id: id, label: label, tab: tab, to: to}}

  # A name starts a sentence as it is spelled.
  defp capital("the " <> rest), do: "The " <> rest
  defp capital(name), do: name

  # ---- The line under the title ---------------------------------------------

  attr :flow, :map, required: true, doc: "`flow/2`"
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

  attr :flow, :map, required: true, doc: "`flow/2`"
  attr :request, :map, required: true
  attr :missing, :list, required: true
  attr :tenant_query, :map, required: true
  attr :word, :map, required: true
  attr :view, :map, default: nil
  attr :spec, :map, default: nil
  attr :can_build, :boolean, required: true
  attr :release_control, :boolean, required: true
  attr :waiving, :boolean, required: true
  attr :asks, :list, required: true
  attr :estimate, :any, default: nil
  attr :can_accept_estimate, :boolean, default: false
  attr :asker, :boolean, default: false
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
      <ol :if={@flow.steps != []} class="space-y-2" id="request-steps">
        <li
          :for={step <- @flow.steps}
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
              name="hero-check"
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
            <span :if={step.done?} class="sr-only">Done:</span>
            <%= cond do %>
              <% active?(@flow, step) -> %>
                <p
                  class="text-base font-semibold break-words text-gray-900 dark:text-white"
                  id="request-next-step-headline"
                >
                  {step.label}
                </p>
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
                <span class="break-words text-gray-600 dark:text-gray-300">{step.label}</span>
                <%!-- Asking takes days, so it is offered before its turn. --%>
                <.body
                  :if={not step.done? and step.mine? and match?({:yes, _}, step.act)}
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

  defp active?(flow, step), do: flow.active != nil and flow.active.id == step.id

  defp stage_words(flow) do
    index = Enum.find_index(flow.stages, &(&1 == flow.at)) + 1
    "#{index}. #{@names[flow.at]}"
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
      <% {:create, pipelines} -> %>
        <DraftsSection.create_button :if={@main} pipelines={pipelines} look={@look} />
      <% {:open, request_id, entry} -> %>
        <.link
          :if={@main}
          id="request-next-draft-open"
          class={[@look, "mt-2"]}
          navigate={DraftsSection.editor_path(@tenant_query, request_id, entry.pipeline.id)}
          data-workbench-open={
            FlowComponents.workbench_key(entry.pipeline.id, nil, request_draft: request_id)
          }
        >
          Open the draft
        </.link>
      <% {:put_in, [%{behind: 0} = entry]} -> %>
        <button
          :if={@main}
          type="button"
          id="request-next-put-in"
          class={[@look, "mt-2"]}
          phx-click="put_draft_into_pipeline"
          phx-value-id={entry.draft.id}
          phx-value-read={DateTime.to_iso8601(entry.draft.updated_at)}
          data-confirm={
            FlowRequestDraft.into_confirm(entry.pipeline.name, entry.draft, @release_control)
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
          drafts={@flow.steps |> drafts_open()}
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

  # The draft the steps hold, for a link from a failing test.
  defp drafts_open(steps) do
    for %{act: {:open, _request, entry}} <- steps, do: entry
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
    <form :if={@waiving} id="waive-yes" phx-submit="waive_yes" class="mt-2">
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
