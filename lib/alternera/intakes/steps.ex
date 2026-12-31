defmodule Alternera.Intakes.Steps do
  @moduledoc """
  A request's way from question to confirmed, as stages with steps
  (`flow/2`), in the words its page says them
  (`AlterneraWeb.RequestLive.NextStep`). The assistant is given the same
  steps (`told/2`), so that the two never say different things.

  The stages are Describe, Approve, Build, Go live and Confirm; Confirm is
  left out when the requester builds the request themselves. The status
  gives the stage, except that a request in progress is at Go live once
  nothing in Build is left. A change after a build puts a built request
  back at Build, for the next version.

  The card lists the steps of the stage, ticked as they are done, and
  opens one: the reader's own first open step, else the first open one
  with who it waits for. Only that step has a primary button. A step that
  does not apply is not listed, and one that the work went past undone is
  `skipped?`, which counts as done, as does one of the steps before the change
  that a person chose to go on without (`Intakes.Plan.skip_attrs/3`), which may
  be brought back. A `soft` step (tasks still open before Go
  live, what a rebuild still has to bring up to date) stops nothing, so it
  opens only when the reader has no other.

  The tests come before the change: they are written in the draft as it was
  taken, a person agrees that they say the right thing, and only then is the
  draft changed until they pass. Work that went the other way shows what of
  it is done.

  `Work.RequestFlow` reads the facts for a caller that has only the
  request; the page has them already.
  """

  alias Alternera.Intakes.Checks
  alias Alternera.Intakes.Drafts
  alias Alternera.Intakes.Estimate
  alias Alternera.Intakes.Plan
  alias Alternera.Intakes.StartPipeline
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.TestTurns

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
          skipped?: boolean(),
          skip: :this | :to | nil,
          bring_back?: boolean(),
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

  @doc "The stages' names."
  @spec names() :: %{atom() => String.t()}
  def names, do: @names

  @doc """
  The request's stages, the one it is `at` (`:done` once nothing is left,
  `:declined`), that stage's steps for the reader, the one that is open
  (`active`), and the `version` being built when it is not the first.

  `facts`: `missing`, `can_build`, `user`, `submittable`, `same_person`,
  `sections` (`Checks.asked_sections/2`), `asks`, `approvable`,
  `estimate` (`estimate_asked/2`), `can_accept_estimate`, `drafts`,
  `start` (`Intakes.Drafts.start/2`), `release_control`, `view` (the
  scenario changes), `word` (`TestTurns.reader/3`), `tasks`, `links`,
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
         behind(request, facts.links) != [])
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
      do:
        {:live, tasks(request, facts) ++ live(request, facts) ++ Enum.reject(build, & &1.done?)},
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
        act: if(writes? and done?, do: button("submit-request", "Submit", "submit"))
      )
    ]
  end

  defp submit_text(_request, %{submittable: false} = facts),
    do: "#{capital(facts.asker)} submits it."

  defp submit_text(_request, %{builds?: true}), do: "Then you approve it and start building."
  defp submit_text(_request, facts), do: "#{facts.builder} then checks it."

  defp approve(request, facts) do
    lines = Checks.checklist(request, facts.asks, facts.sections)
    line = fn id -> Enum.find(lines, &(elem(&1, 0) == id)) end
    go = fn id -> Checks.check_target(id, request, facts.sections) end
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

    {create, change} = draft_steps(request, facts, started?)
    before = plan_steps(request, facts, started?)
    {write, pass} = test_steps(request, facts, started?)

    [start | before] ++
      start_pipeline(request, facts, started?, before) ++
      create ++
      write ++
      change ++
      pass ++
      estimate(request, facts, true) ++
      left(request, facts, started?)
  end

  # What comes before the drafts, and a person's review of it. Work that began
  # without them goes on: those not done then are skipped. A plan or a task
  # changed after the review is read again.
  defp plan_steps(request, facts, started?) do
    mine? = started? and facts.builds?

    under_way? =
      facts.drafts != [] or facts.start == :changed or match?({:more, _}, facts.start) or
        TestTurns.all_proven?(facts.view)

    state = Plan.state(request, facts.tasks)
    reviewed? = match?({:reviewed, _check}, state)
    changed? = match?({:changed, _check}, state)
    earlier? = changed? and Plan.earlier_build?(request, elem(state, 1))
    past? = under_way? or reviewed? or changed?
    waits = if not mine?, do: "#{facts.builder} does this."
    skipped = Plan.skipped(request)

    [
      step("analyze", "Analyze", Plan.analysis(request) != nil,
        mine?: mine?,
        skipped?: past?,
        text:
          waits || "How the pipelines work today, what the traffic shows, and what is unclear.",
        act: :analyze
      ),
      step("plan", "Make a plan", state != :none,
        mine?: mine?,
        skipped?: past?,
        text:
          waits || "What changes in which pipeline, what stays, and a test for each scenario.",
        act: :plan
      ),
      step("plan_tasks", "Create the tasks", facts.tasks != [] or Plan.no_tasks?(request),
        mine?: mine?,
        skipped?: past?,
        text: waits || "What there is to do, in pieces. A small request needs none.",
        act: :plan_tasks
      ),
      step("review", "Review the plan", reviewed?,
        mine?: mine?,
        # Without a plan there is nothing to review.
        skipped?:
          (under_way? and not (changed? and not earlier?)) or
            ("plan" in skipped and state == :none),
        text:
          waits ||
            if(changed?,
              do: read_again(request, elem(state, 1)),
              else: "Read the plan and its tasks, and say that they look right."
            ),
        act: {:review, Plan.seen(request, facts.tasks)}
      )
    ]
    |> Enum.map(&may_skip(&1, skipped, :this))
  end

  # A flow without a pipeline needs one before there is anything to change. When
  # the request has no pipeline at all it holds the rest up; once its flows name
  # one, a further flow may wait. A request about pipelines of its own names on
  # its flows what is around them, which it need not start.
  defp start_pipeline(request, facts, started?, before) do
    flows = StartPipeline.flows(request)
    none? = facts.drafts == [] and facts.start == :none
    own? = not none? and Drafts.said(request, facts.links) != []

    if flows == [] or own? or TestTurns.all_proven?(facts.view) do
      []
    else
      mine? = started? and facts.builds?
      to = if none? and Enum.any?(before, &(not &1.done?)), do: :to, else: :this

      [
        step("start_pipeline", "Start the pipeline", false,
          mine?: mine?,
          soft?: not none?,
          text: if(mine?, do: without_pipeline(flows), else: "#{facts.builder} does this."),
          act: :start_pipeline
        )
        |> may_skip(Plan.skipped(request), to)
      ]
    end
  end

  defp without_pipeline([{flow, at}]), do: "#{flow_name(flow, at)} has no pipeline yet."

  defp without_pipeline(flows) do
    names = Enum.map_join(flows, ", ", fn {flow, at} -> flow_name(flow, at) end)
    "These have no pipeline yet: #{names}."
  end

  defp flow_name(flow, at), do: flow["name"] || "Flow #{at + 1}"

  defp read_again(request, check) do
    if Plan.earlier_build?(request, check),
      do: "The plan was reviewed for an earlier version. Read it again for this one.",
      else: "The plan or its tasks changed after the review. Read them again."
  end

  # The drafts: one of every pipeline the request is about, and the change of
  # them, which comes after the tests (`{create, change}`). One
  # saved since the work started without a draft, or put in already, is
  # changed. Once every scenario is proven no other draft is asked for.
  defp draft_steps(request, facts, started?) do
    mine? = started? and facts.builds?
    held = MapSet.new(facts.drafts, &to_string(&1.pipeline.id))
    proven? = started? and TestTurns.all_proven?(facts.view)

    case {facts.drafts, facts.start} do
      {[], :changed} ->
        {[], [step("change", "Change the pipeline", true)]}

      {[], :none} ->
        {[], []}

      {drafts, start} ->
        missing =
          case start do
            {_start_or_more, pipelines} ->
              Enum.reject(pipelines, fn {id, _} -> to_string(id) in held end)

            _changed_or_none ->
              []
          end

        {[create_step(missing, facts, mine?, proven?)],
         [change_step(request, drafts, missing, facts, mine?, proven?)]}
    end
  end

  defp create_step([], _facts, _mine?, _proven?), do: step("draft", "Create a draft", true)

  defp create_step(missing, facts, mine?, proven?) do
    step("draft", create_words(missing), proven?,
      mine?: mine?,
      text:
        if(mine?,
          do: "You change and test a copy. The pipeline stays as it is.",
          else: "#{facts.builder} does this."
        ),
      act: {:create, missing}
    )
  end

  defp change_step(request, drafts, missing, facts, mine?, proven?) do
    untouched = Enum.filter(drafts, &(&1.draft.save_number == 0))

    label =
      if match?([_, _ | _], drafts ++ missing), do: "Change the drafts", else: "Change the draft"

    step("change", label, untouched == [] and (missing == [] or proven?),
      mine?: mine? and drafts != [],
      text:
        if(mine?,
          do: untouched != [] && Enum.map_join(untouched, ", ", & &1.pipeline.name),
          else: "#{facts.builder} does this."
        ) || nil,
      act: drafts != [] && {:open, request.id, List.first(untouched) || hd(drafts)}
    )
  end

  # What the scenarios' tests wait for, under the rule on tests: what comes
  # before the change, and that they pass after it.
  defp test_steps(request, facts, started?) do
    if TestTurns.tells?(request, facts.view) do
      turns = Map.new(TestTurns.turns(request, facts.view, facts.word), &{&1.what, &1})
      # Before the start only a person's word is asked for.
      mine = &(&1 != nil and &1.mine? and started?)

      {asked(turns) ++ placed(turns, mine) ++ written(turns, mine),
       passing(turns, facts.view, mine)}
    else
      {[], []}
    end
  end

  defp asked(%{question: turn}),
    do: [
      step("question", "Answer the open questions", false,
        mine?: turn.mine?,
        text: turn.text,
        act: {:turn, turn}
      )
    ]

  defp asked(_turns), do: []

  defp placed(%{place: turn}, mine),
    do: [
      step("place", "Place the scenarios under features", false,
        mine?: mine.(turn),
        text: turn.text,
        act: {:turn, turn}
      )
    ]

  defp placed(_turns, _mine), do: []

  defp written(%{any: _any} = turns, mine) do
    write = turns[:write]
    agree = turns[:agree]

    [
      step("write", "Write the tests", write == nil,
        mine?: mine.(write),
        text: write && write.text,
        act: write && {:turn, write}
      ),
      step("agree", "Agree that the tests are right", agree == nil and write == nil,
        mine?: agree != nil and agree.mine?,
        text: agree && agree.text,
        act: agree && {:turn, agree}
      )
    ]
  end

  defp written(_turns, _mine), do: []

  defp passing(%{any: _any} = turns, view, mine) do
    pass =
      turns[:failing] || turns[:cannot_run] || turns[:run] || turns[:off] || turns[:before_change]

    [
      step("pass", "Make the tests pass", TestTurns.all_proven?(view),
        mine?: mine.(pass),
        text: pass && pass.text,
        act: pass && {:turn, pass}
      )
    ]
  end

  defp passing(_turns, _view, _mine), do: []

  # What is left that stops nothing on a rebuild: what was built against an
  # older version.
  defp left(_request, _facts, false), do: []

  defp left(request, facts, true) do
    behind = if request.build_number > 0, do: behind(request, facts.links), else: []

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
  end

  # The tasks are the work itself, ticked off along the way: only those still
  # open when it is about to go live are a step.
  defp tasks(_request, facts) do
    case Enum.count(facts.tasks, &(&1.state != :done)) do
      0 ->
        []

      open ->
        [
          step("tasks", "Finish the tasks (#{open} left)", false,
            mine?: facts.builds?,
            soft?: true,
            text: "#{open} of #{length(facts.tasks)} left. They hold nothing up.",
            act: go_to("request-next-tasks", "Show the tasks", {"work", ""})
          )
        ]
    end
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
    skipped? = not done? and opts[:skipped?] == true

    %{
      id: id,
      label: label,
      done?: done? or skipped?,
      skipped?: skipped?,
      skip: nil,
      bring_back?: false,
      mine?: opts[:mine?] || false,
      soft?: opts[:soft?] || false,
      text: opts[:text],
      act: opts[:act] || nil
    }
  end

  # A step a person may go on without, or did (`skipped`): one that is done, or
  # that the work went past anyway, is neither.
  defp may_skip(%{done?: true} = step, _skipped, _how), do: step

  defp may_skip(step, skipped, how) do
    cond do
      step.id in skipped -> %{step | done?: true, skipped?: true, bring_back?: step.mine?}
      step.mine? -> %{step | skip: how}
      true -> step
    end
  end

  defp button(id, label, event, opts \\ []),
    do: {:button, %{id: id, label: label, event: event, disabled: opts[:disabled] || false}}

  defp go_to(_id, _label, nil), do: nil
  defp go_to(id, label, {tab, to}), do: {:go, %{id: id, label: label, tab: tab, to: to}}

  # A name starts a sentence as it is spelled.
  defp capital("the " <> rest), do: "The " <> rest
  defp capital(name), do: name

  @doc """
  Where an estimate the requester asked for stands, while the request is
  submitted, approved or in progress: `:missing` (none given yet),
  `:given` (to accept), `:changed` (accepted, and changed since) or
  `{:accepted, word}`. Nil when none was asked for, when the same person
  asks and builds (`same_person`), and outside those statuses.
  """
  @spec estimate_asked(map(), boolean()) ::
          :missing | :given | :changed | {:accepted, map()} | nil
  def estimate_asked(%{estimate_wanted: true, status: status} = request, false)
      when status in [:submitted, :approved, :in_progress] do
    accepted = Submissions.estimate_accepted(request)

    cond do
      accepted -> {:accepted, accepted}
      not Estimate.given?(request.estimate) -> :missing
      is_map(request.estimate_accepted) -> :changed
      true -> :given
    end
  end

  def estimate_asked(_request, _same_person), do: nil

  @doc "The objects built against an older version than the request's."
  @spec behind(map(), [map()]) :: [map()]
  def behind(request, links) do
    Enum.filter(links, fn %{link: link} ->
      against = link.built_version || request.built_version
      is_integer(against) and against < request.version
    end)
  end

  @doc "The step that creates the drafts, in words: every pipeline by name."
  @spec create_words([{String.t(), String.t()}]) :: String.t()
  def create_words([{_id, name}]), do: "Create a draft of #{name}"

  def create_words(pipelines) do
    {last, names} = pipelines |> Enum.map(&elem(&1, 1)) |> List.pop_at(-1)
    "Create a draft of #{Enum.join(names, ", ")} and #{last}"
  end

  defp person_name(nil, nobody), do: nobody
  defp person_name(user, _nobody), do: Submissions.user_name(user)

  # ---- What the assistant is told --------------------------------------------

  # The steps that are a person's own word or decision, and whose traffic or
  # colleagues feel: the assistant does none of them unasked.
  @persons ~w(review start_pipeline check estimate question agree approve live mark confirm)

  @doc """
  The flow as the assistant is told it: every stage, the steps of the current
  one numbered in the page's words with done, next or open, and what the next
  one takes: the call that does it, or whose it is. `drafts` are the drafts
  the request holds. The next step is the first one open, in order, whoever
  reads it: the assistant passes none over.
  """
  @spec told(flow(), map(), [map()]) :: map()
  def told(%{at: :declined}, _request, _drafts), do: %{stage: "Declined", steps: []}
  def told(%{at: :done}, _request, _drafts), do: %{stage: "Done", steps: []}

  def told(flow, request, drafts) do
    next = Enum.find(flow.steps, &(not &1.done? and not &1.soft?))

    steps =
      for {step, number} <- Enum.with_index(flow.steps, 1) do
        state =
          cond do
            step.skipped? -> "skipped"
            step.done? -> "done"
            next && step.id == next.id -> "next"
            true -> "open"
          end

        %{number: number, step: step.label, state: state}
        |> put_line(not step.done? && step.text, :says)
        |> put_line(not step.done? && whose(step, request), :who)
        |> put_line(not step.done? && how(step, request, drafts), :how)
      end

    %{
      stages: Enum.map(flow.stages, &@names[&1]),
      stage: @names[flow.at],
      steps: steps
    }
  end

  defp put_line(map, text, key) when is_binary(text), do: Map.put(map, key, text)
  defp put_line(map, _none, _key), do: map

  # A step of a person's, for the assistant to stop at. It starts an approved
  # request (`Validations.NotByAssistant`), never the next version of a built one.
  defp persons?(%{id: "yes-" <> _system}, _request), do: true
  defp persons?(%{id: "start"}, request), do: request.status == :built
  defp persons?(%{id: id}, _request), do: id in @persons

  defp whose(step, request),
    do: if(persons?(step, request), do: "a person", else: "you, the assistant")

  # How the assistant does an open step, or what it says when it is a
  # person's. The arguments are written out to be copied into the call.
  defp how(%{id: "answer"}, request, _drafts),
    do:
      ~s|Ask the user what is missing (missing_required) and write it with update_request {"request": "#{request.id}", "answers": {…}}.|

  defp how(%{id: "submit"}, request, _drafts),
    do: ~s|When the user asks you to: submit_request {"request": "#{request.id}"}.|

  defp how(%{id: "flows"}, request, _drafts),
    do: ~s|update_request {"request": "#{request.id}", "flows": […]}.|

  defp how(%{id: "start"}, %{status: :approved} = request, _drafts),
    do:
      ~s|When the user asks to start or build: change_request_status {"request": "#{request.id}", "to": "in_progress"}.|

  defp how(%{id: "analyze"}, request, _drafts),
    do:
      "Do this now, without asking first. Read the request (get_request), its scenarios, every " <>
        "pipeline it names or its text or plan speaks of (get_pipeline_text; list_pipelines finds " <>
        "one by name) and what recorded traffic shows (search_http_proxy_logs). Write briefly what " <>
        "you found and what is unclear, no plan yet: plan_request " <>
        ~s|{"request": "#{request.id}", "analysis": <Markdown>}. Only when the plan cannot be made | <>
        "without an answer from a person: ask it with add_message " <>
        ~s|{"on": "request", "id": "#{request.id}", "kind": "question", "body": …}, say so and stop. | <>
        "Otherwise go on with the plan in this turn."

  defp how(%{id: "plan"}, request, _drafts),
    do: "Do this now, without asking first. " <> plan_words(request) <> " Go on with the tasks."

  defp how(%{id: "plan_tasks"}, request, _drafts),
    do:
      "Do this now, in the same turn: add_task " <>
        ~s|{"request": "#{request.id}", "title": …, "assignee": "assistant"} for each piece of the | <>
        "plan. When it is one or two small changes, none are needed: plan_request " <>
        ~s|{"request": "#{request.id}", "no_tasks": true}. Then stop for the review.|

  # What stands there may be a person's note rather than a whole plan.
  defp how(%{id: "review"}, request, _drafts),
    do:
      "The request has a plan text (get_request, plan). If it does not say yet what changes in " <>
        "which pipeline and step and which test proves each scenario, or the request changed " <>
        "since, complete it now, without " <>
        "asking first. " <>
        plan_words(request) <>
        about(request) <>
        " Then stop: tell the user the plan and its tasks, and ask them to read it on the " <>
        "request's page, under Plan, and press The plan looks right. You cannot mark it. Only if " <>
        "they say in words to go on without that, pass without_plan: true to create_pipeline_draft."

  defp how(%{id: "start_pipeline"}, request, _drafts),
    do:
      "Stop here. Ask the user which pipeline runs the flow. One that exists (list_pipelines): " <>
        ~s|link_request {"request": "#{request.id}", "kind": "pipeline", "target": <its id>}. A new one: they press Start a pipeline | <>
        "on the request's page, which creates it turned off and opens its draft."

  defp how(%{id: "draft"}, request, _drafts),
    do:
      ~s|create_pipeline_draft {"request": "#{request.id}"} starts all of them. When the plan | <>
        "changes another pipeline too, call it for that one as well, with its pipeline_id. " <>
        "Then write the tests in the drafts, before you change them."

  defp how(%{id: "change"}, request, drafts) do
    untouched = Enum.filter(drafts, &(&1.draft.save_number == 0))

    "For each draft still to change: get_pipeline_text, change the text, save_pipeline_text " <>
      "with the same ids and expected_updated_at: " <> each(request, untouched) <> ticks(request)
  end

  defp how(%{id: "write"}, request, drafts),
    do:
      "Before any draft is changed: read the scenarios (scenario_changes of get_request) and " <>
        "write one test for each with save_pipeline_text (tests, no text), in " <>
        each(request, drafts) <>
        " The save runs them: say which fail, as they should until the draft is changed. One " <>
        "that passes already is fine when its scenario says what must stay as it is." <>
        ~s| Then link each: plan_request {"request": "#{request.id}", "scenarios": | <>
        ~s|[{"id": <scenario id>, "tests": [<test id>]}]}.|

  defp how(%{id: "place"}, request, _drafts),
    do:
      ~s|plan_request {"request": "#{request.id}", "scenarios": [{"id": <scenario id>, "feature": <name>}]}.|

  defp how(%{id: "pass"}, request, drafts),
    do:
      "Change the request draft, never an agreed test, until its tests pass; run them with " <>
        "run_pipeline_tests and scope " <>
        each(request, drafts) <>
        " One that cannot run lacks a recorded answer: say so." <> ticks(request)

  defp how(%{id: "agree"}, _request, _drafts),
    do:
      "Stop here. List the tests in plain words, what each sends and checks, and ask the user " <>
        "to agree on them on the request's page: that each says the right thing, not that it " <>
        "passes. You cannot agree for them; do not say it is done, and do not change a draft " <>
        "before they have."

  defp how(%{id: "tasks"}, request, _drafts),
    do:
      ~s|list_tasks {"request": "#{request.id}"} shows them. Tick off each one you have done with | <>
        "update_task and state done."

  defp how(%{id: "behind"}, _request, _drafts), do: nil

  defp how(step, request, _drafts) do
    if persons?(step, request),
      do: "Stop here and say that this is the person's to do on the request's page."
  end

  defp plan_words(request),
    do:
      "Write a short plan from the analysis: what changes in which pipeline and step, what stays " <>
        "as it is, and one test per scenario. " <>
        ~s|Save it with plan_request {"request": "#{request.id}", "decisions": <the plan, Markdown>, | <>
        ~s|"expected_updated_at": <get_request's updated_at>}, with every word a person wrote kept | <>
        "at the top. " <>
        ~s|Give "pipelines": [<name or id>] with every pipeline the plan changes: it links them | <>
        "to the request, so that its page names them all before the review."

  # The pipelines the drafts would be of, for the reader of the plan to check.
  defp about(request) do
    case Drafts.wanted(request, Submissions.resolve_links(request)) do
      [] ->
        " No pipeline is linked to the request yet: give the plan's pipelines."

      pipelines ->
        " Drafts will be made of #{Enum.map_join(pipelines, ", ", &elem(&1, 1))}: when the plan " <>
          "changes another pipeline too, link it with plan_request's pipelines."
    end
  end

  defp ticks(request),
    do:
      ~s| Tick off each task you have done (list_tasks {"request": "#{request.id}"}) with | <>
        "update_task and state done."

  defp each(_request, []), do: "the request drafts."

  defp each(request, drafts),
    do:
      Enum.map_join(drafts, ", ", fn entry ->
        ~s|{"request": "#{request.id}", "pipeline_id": "#{entry.pipeline.id}"}|
      end) <> "."
end
